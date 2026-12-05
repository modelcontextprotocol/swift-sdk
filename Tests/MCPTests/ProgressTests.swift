import Foundation
import Testing

@testable import MCP

@Suite("Progress Tests")
struct ProgressTests {
    // MARK: - ProgressToken Tests

    @Test("ProgressToken string encoding and decoding")
    func testProgressTokenStringEncodingDecoding() throws {
        let token = ProgressToken.string("test-token-123")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(token)
        let decoded = try decoder.decode(ProgressToken.self, from: data)

        #expect(decoded == token)
        if case .string(let value) = decoded {
            #expect(value == "test-token-123")
        } else {
            #expect(Bool(false), "Expected string token")
        }
    }

    @Test("ProgressToken number encoding and decoding")
    func testProgressTokenIntegerEncodingDecoding() throws {
        let token = ProgressToken.number(42)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(token)
        let decoded = try decoder.decode(ProgressToken.self, from: data)

        #expect(decoded == token)
        if case .number(let value) = decoded {
            #expect(value == 42)
        } else {
            #expect(Bool(false), "Expected number token")
        }
    }

    @Test("ProgressToken random generation")
    func testProgressTokenUnique() {
        let token1 = ProgressToken.random
        let token2 = ProgressToken.random

        #expect(token1 != token2)

        if case .string(let value1) = token1, case .string(let value2) = token2 {
            #expect(value1 != value2)
        } else {
            #expect(Bool(false), "Expected string tokens")
        }
    }

    @Test("ProgressToken hashable")
    func testProgressTokenHashable() {
        let token1 = ProgressToken.string("test")
        let token2 = ProgressToken.string("test")
        let token3 = ProgressToken.number(1)
        let token4 = ProgressToken.number(1)

        #expect(token1 == token2)
        #expect(token3 == token4)
        #expect(token1 != token3)

        let set: Set<ProgressToken> = [token1, token2, token3, token4]
        #expect(set.count == 2)
    }

    @Test("String tokens with different scalars are different tokens, also when canonically equivalent")
    func testProgressTokenCanonicallyEquivalentStringsDiffer() {
        for (first, second) in IDTests.canonicallyEquivalentPairs {
            #expect(first == second, "the pair must be canonically equivalent")
            #expect(ProgressToken.string(first) != ProgressToken.string(second))
            #expect(Set([ProgressToken.string(first), ProgressToken.string(second)]).count == 2)
            // By assignment: a literal with keys that are equal traps.
            var progress: [ProgressToken: String] = [:]
            progress[.string(first)] = "first"
            progress[.string(second)] = "second"
            #expect(progress.count == 2)
            #expect(progress[.string(first)] == "first")
            #expect(progress[.string(second)] == "second")
        }
    }

    @Test("Equal tokens hash alike; a string and an integer with the same text differ")
    func testProgressTokenEqualTokensHashAlike() {
        let spelled = ProgressToken.string("e\u{301}")
        let built = ProgressToken.string(String(decoding: Array("e\u{301}".utf16), as: UTF16.self))
        #expect(spelled == built)
        #expect(spelled.hashValue == built.hashValue)
        #expect(ProgressToken.string("1") != .number(1))
        #expect(Set([ProgressToken.string("1"), .number(1)]).count == 2)
        #expect(ProgressToken.number(7).hashValue == ProgressToken.number(7).hashValue)
        #if canImport(ObjectiveC)
            let native = "r\u{E9}q-\u{212A}"
            let bridged = NSString(string: native) as String
            #expect(ProgressToken.string(native) == .string(bridged))
            #expect(ProgressToken.string(native).hashValue == ProgressToken.string(bridged).hashValue)
        #endif
    }

    // MARK: - RequestMeta Tests

    @Test("RequestMeta empty initialization")
    func testRequestMetaEmptyInit() throws {
        let meta = Metadata()

        #expect(meta.progressToken == nil)
        #expect(meta.fields.isEmpty)
    }

    @Test("RequestMeta with progress token")
    func testRequestMetaWithProgressToken() throws {
        let token = ProgressToken.string("my-token")
        let meta = Metadata(progressToken: token)

        #expect(meta.progressToken == token)
        #expect(meta.fields["progressToken"] == .string("my-token"))
    }

    @Test("RequestMeta with number progress token")
    func testRequestMetaWithIntegerProgressToken() throws {
        let token = ProgressToken.number(42)
        let meta = Metadata(progressToken: token)

        #expect(meta.progressToken == token)
        #expect(meta.fields["progressToken"] == .int(42))
    }

    @Test("RequestMeta encoding with progress token")
    func testRequestMetaEncodingWithProgressToken() throws {
        let token = ProgressToken.string("my-token")
        let meta = Metadata(progressToken: token)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(meta)
        let decoded = try decoder.decode(Metadata.self, from: data)

        #expect(decoded.progressToken == token)
    }

    @Test("RequestMeta encoding without progress token")
    func testRequestMetaEncodingWithoutProgressToken() throws {
        let meta = Metadata()

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(meta)
        let decoded = try decoder.decode(Metadata.self, from: data)

        #expect(decoded.progressToken == nil)
    }

    @Test("RequestMeta JSON representation with progress token")
    func testRequestMetaJSONWithProgressToken() throws {
        let token = ProgressToken.string("test-token")
        let meta = Metadata(progressToken: token)

        let encoder = JSONEncoder()
        let data = try encoder.encode(meta)
        let jsonString = String(data: data, encoding: .utf8)!

        #expect(jsonString.contains("progressToken"))
        #expect(jsonString.contains("test-token"))
    }

    @Test("RequestMeta with additional fields")
    func testRequestMetaWithAdditionalFields() throws {
        let meta = Metadata(
            progressToken: .string("token"),
            fields: ["customField": .string("customValue")]
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(meta)
        let decoded = try decoder.decode(Metadata.self, from: data)

        #expect(decoded.progressToken == .string("token"))
        #expect(decoded.fields["customField"] == .string("customValue"))
    }

    @Test("RequestMeta with only additional fields")
    func testRequestMetaWithOnlyAdditionalFields() throws {
        let meta = Metadata(fields: [
            "customKey": .int(123),
            "anotherKey": .string("value")
        ])

        #expect(meta.progressToken == nil)
        #expect(meta.fields["customKey"] == .int(123))
        #expect(meta.fields["anotherKey"] == .string("value"))
    }


    // MARK: - ProgressNotification Tests

    @Test("ProgressNotification name")
    func testProgressNotificationName() {
        #expect(ProgressNotification.name == "notifications/progress")
    }

    @Test("ProgressNotification parameters encoding and decoding")
    func testProgressNotificationParametersEncodingDecoding() throws {
        let params = ProgressNotification.Parameters(
            progressToken: .string("test-token"),
            progress: 50,
            total: 100,
            message: "Processing..."
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(ProgressNotification.Parameters.self, from: data)

        #expect(decoded.progressToken == .string("test-token"))
        #expect(decoded.progress == 50)
        #expect(decoded.total == 100)
        #expect(decoded.message == "Processing...")
    }

    @Test("ProgressNotification parameters without optional fields")
    func testProgressNotificationParametersWithoutOptionals() throws {
        let params = ProgressNotification.Parameters(
            progressToken: .number(42),
            progress: 75
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(ProgressNotification.Parameters.self, from: data)

        #expect(decoded.progressToken == .number(42))
        #expect(decoded.progress == 75)
        #expect(decoded.total == nil)
        #expect(decoded.message == nil)
    }

    @Test("ProgressNotification message creation")
    func testProgressNotificationMessage() throws {
        let params = ProgressNotification.Parameters(
            progressToken: .string("my-token"),
            progress: 30,
            total: 100,
            message: "Step 3 of 10"
        )

        let message = ProgressNotification.message(params)

        #expect(message.method == "notifications/progress")
        #expect(message.params.progressToken == .string("my-token"))
        #expect(message.params.progress == 30)
        #expect(message.params.total == 100)
        #expect(message.params.message == "Step 3 of 10")
    }

    // MARK: - CallTool with _meta Tests

    @Test("CallTool parameters without meta")
    func testCallToolParametersWithoutMeta() throws {
        let params = CallTool.Parameters(name: "test_tool", arguments: ["key": "value"])

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(CallTool.Parameters.self, from: data)

        #expect(decoded.name == "test_tool")
        #expect(decoded.arguments?["key"] == .string("value"))
        #expect(decoded.meta == nil)

        // Verify _meta is not included in JSON when nil
        let jsonString = String(data: data, encoding: .utf8)!
        #expect(!jsonString.contains("_meta"))
    }

    @Test("CallTool parameters with progress token")
    func testCallToolParametersWithProgressToken() throws {
        let token = ProgressToken.string("call-tool-token")
        let meta = Metadata(progressToken: token)
        let params = CallTool.Parameters(name: "test_tool", arguments: ["key": "value"], meta: meta)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(CallTool.Parameters.self, from: data)

        #expect(decoded.name == "test_tool")
        #expect(decoded.arguments?["key"] == .string("value"))
        #expect(decoded.meta?.progressToken == token)

        // Verify _meta is included in JSON
        let jsonString = String(data: data, encoding: .utf8)!
        #expect(jsonString.contains("_meta"))
        #expect(jsonString.contains("progressToken"))
        #expect(jsonString.contains("call-tool-token"))
    }

    @Test("CallTool request encoding with progress token")
    func testCallToolRequestEncodingWithProgressToken() throws {
        let token = ProgressToken.string("request-token")
        let meta = Metadata(progressToken: token)
        let request = CallTool.request(.init(name: "my_tool", arguments: ["arg": 42], meta: meta))

        let encoder = JSONEncoder()
        let data = try encoder.encode(request)
        let jsonString = String(data: data, encoding: .utf8)!

        // Note: JSON encoding may escape forward slashes as \/
        #expect(jsonString.contains("tools") && jsonString.contains("call"))
        #expect(jsonString.contains("my_tool"))
        #expect(jsonString.contains("_meta"))
        #expect(jsonString.contains("progressToken"))
        #expect(jsonString.contains("request-token"))
    }

    @Test("CallTool request decoding with _meta")
    func testCallToolRequestDecodingWithMeta() throws {
        let jsonString = """
            {
                "jsonrpc": "2.0",
                "id": "test-id",
                "method": "tools/call",
                "params": {
                    "_meta": {
                        "progressToken": "decoded-token"
                    },
                    "name": "decoded_tool",
                    "arguments": {"x": 10}
                }
            }
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let request = try decoder.decode(Request<CallTool>.self, from: data)

        #expect(request.id == "test-id")
        #expect(request.method == "tools/call")
        #expect(request.params.name == "decoded_tool")
        #expect(request.params.arguments?["x"] == .int(10))
        #expect(request.params.meta?.progressToken == .string("decoded-token"))
    }

    @Test("CallTool request decoding without _meta")
    func testCallToolRequestDecodingWithoutMeta() throws {
        let jsonString = """
            {
                "jsonrpc": "2.0",
                "id": "test-id",
                "method": "tools/call",
                "params": {
                    "name": "tool_without_meta",
                    "arguments": {"y": 20}
                }
            }
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let request = try decoder.decode(Request<CallTool>.self, from: data)

        #expect(request.params.name == "tool_without_meta")
        #expect(request.params.arguments?["y"] == .int(20))
        #expect(request.params.meta == nil)
    }

    @Test("Client notification updates should fire when server sends them")
    func testClientNotificationUpdates() async throws {
        let pair = InMemoryTransport.makePair()
        let client = Client(info: .init(name: "testClient", version: "1"), configuration: .handshake)
        let token = ProgressToken.random

        var progresses: [Double] = []
        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            let receivedToken = message.params.progressToken
            #expect(receivedToken == token)
            await MainActor.run {
                progresses.append(message.params.progress)
            }
        }

        let server = Server(info: .init(name: "testServer", version: "1"))
        let expectedToolCallResult = CallTool.Result(content: [.text("success")])
        await server.setHandler(for: CallTool.self) { _, context in
            for i in 1...5 {
                try await context.reportProgress(Double(i * 20))
            }

            return .init(content: [.text("success")])
        }

        try await server.start(transport: pair.server)
        try await client.connect(transport: pair.client)
        let context = try await client.startToolCall(name: "random", meta: Metadata(progressToken: token))
        let result = try await context.value

        #expect(progresses == [20, 40, 60, 80, 100])
        #expect(result.content == expectedToolCallResult.content)
        #expect(result.isError == false)
    }

    @Test("ProgressToken.number encodes as a JSON number and ProgressToken.random is a string")
    func testProgressTokenNumberWireAndRandom() throws {
        let wire = try wireString(ProgressToken.number(1))
        #expect(wire == "1")
        let decoded = try JSONDecoder().decode(ProgressToken.self, from: Data(wire.utf8))
        #expect(decoded == .number(1))

        if case .string(let value) = ProgressToken.random {
            #expect(!value.isEmpty)
        } else {
            Issue.record("Expected ProgressToken.random to be a .string")
        }
    }

    @Test("ProgressToken supports string and integer literals")
    func testProgressTokenLiterals() throws {
        let stringToken: ProgressToken = "tok"
        let numberToken: ProgressToken = 42

        #expect(stringToken == .string("tok"))
        #expect(numberToken == .number(42))
        #expect(try wireString(stringToken) == #""tok""#)
        #expect(try wireString(numberToken) == "42")

        let metaString = Metadata(progressToken: "tok")
        let metaNumber = Metadata(progressToken: 42)
        #expect(metaString.progressToken == .string("tok"))
        #expect(metaNumber.progressToken == .number(42))

        let paramsString = ProgressNotification.Parameters(progressToken: "tok", progress: 1)
        let paramsNumber = ProgressNotification.Parameters(progressToken: 42, progress: 2)
        #expect(paramsString.progressToken == .string("tok"))
        #expect(paramsNumber.progressToken == .number(42))
    }

    @Test("Metadata(fields:) encodes directly as a JSON object")
    func testMetadataFieldsWireEncoding() throws {
        let meta = Metadata(fields: ["k": "v"])
        let wire = try wireString(meta)
        #expect(wire == #"{"k":"v"}"#)
        let decoded = try JSONDecoder().decode(Metadata.self, from: Data(wire.utf8))
        #expect(decoded == meta)
    }

    @Test("RequestHandle.progress yields updates in order, finishes at response, and notification handlers still run")
    func testRequestHandleProgressYieldsInOrderAndFinishesAtResponse() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.reportProgress(1, total: 3, message: "one")
            try await context.reportProgress(2, total: 3, message: "two")
            try await context.reportProgress(3, total: 3, message: "three")
            return .init(content: [.text("done")])
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        actor Recorder {
            var values: [Double] = []
            func add(_ v: Double) { values.append(v) }
        }
        let handlerSeen = Recorder()

        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            await handlerSeen.add(message.params.progress)
        }
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let token = ProgressToken.string("handle-prog-1")
        let handle = try await client.startToolCall(name: "work", meta: Metadata(progressToken: token))

        var streamed: [ProgressNotification.Parameters] = []
        for await update in handle.progress {
            streamed.append(update)
        }
        let result = try await handle.value
        #expect(result.content == [.text("done")])
        #expect(streamed.map(\.progress) == [1, 2, 3])
        #expect(streamed.map(\.message) == ["one", "two", "three"])
        #expect(streamed.allSatisfy { $0.progressToken == token && $0.total == 3 })
        #expect(await handlerSeen.values == [1, 2, 3])
    }

    @Test("RequestHandle.progress yields nothing when request has no progress token")
    func testRequestHandleProgressWithoutTokenFinishesImmediately() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.text("ok")])
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(info: .init(name: "c", version: "1"))
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let handle = try await client.startToolCall(name: "no-token")
        var count = 0
        for await _ in handle.progress {
            count += 1
        }
        #expect(count == 0)
        let result = try await handle.value
        #expect(result.content == [.text("ok")])
    }

    @Test("RequestHandle.progress finishes on failure, cancel, and disconnect")
    func testRequestHandleProgressFinishesOnFailureCancelAndDisconnect() async throws {
        // 1. Server returns protocol error
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: CallTool.self) { _, context in
                try await context.reportProgress(1, total: 2)
                throw MCPError.invalidParams("boom")
            }
            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }

            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            _ = try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect() } }

            let handle = try await client.startToolCall(name: "fail", meta: Metadata(progressToken: .string("tok-fail")))
            var seen: [Double] = []
            for await update in handle.progress {
                seen.append(update.progress)
            }
            #expect(seen == [1])
            await #expect(throws: MCPError.self) { _ = try await handle.value }
        }

        // 2. Client cancels handle
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: CallTool.self) { _, context in
                try await context.reportProgress(1, total: 10)
                try await Task.sleep(for: .seconds(60))
                return .init(content: [])
            }
            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }

            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            _ = try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect() } }

            let handle = try await client.startToolCall(name: "slow", meta: Metadata(progressToken: .string("tok-cancel")))
            var iterator = handle.progress.makeAsyncIterator()
            let first = await iterator.next()
            #expect(first?.progress == 1)
            await handle.cancel(reason: "done waiting")
            #expect(await iterator.next() == nil)
            await #expect(throws: CancellationError.self) { _ = try await handle.value }
        }

        // 3. Client disconnects while request is in flight
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: CallTool.self) { _, context in
                try await context.reportProgress(1, total: 10)
                try await Task.sleep(for: .seconds(60))
                return .init(content: [])
            }
            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }

            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            _ = try await client.connect(transport: clientTransport)

            let handle = try await client.startToolCall(name: "slow", meta: Metadata(progressToken: .string("tok-disc")))
            var iterator = handle.progress.makeAsyncIterator()
            let first = await iterator.next()
            #expect(first?.progress == 1)
            await client.disconnect()
            #expect(await iterator.next() == nil)
            do {
                _ = try await handle.value
                Issue.record("Expected error after disconnect")
            } catch MCPError.connectionClosed {
                // Expected
            } catch is CancellationError {
                // Also expected for MRTR-wrapped tool calls cancelled during detachConnection
            } catch {
                Issue.record("Unexpected error after disconnect: \(error)")
            }
        }
    }

    @Test("RequestHandle.progress keeps one sequence across multi-round-trip rounds")
    func testRequestHandleProgressAcrossMRTRRounds() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, context in
            if params.inputResponses?["confirm"] == nil {
                try await context.reportProgress(1, total: 2, message: "round-1")
                return .inputRequired(.requests(["confirm": .elicitation(message: "Proceed?")]))
            }
            try await context.reportProgress(2, total: 2, message: "round-2")
            return .init(content: [.text("complete")])
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init(form: .init()))
        )
        await client.setElicitationHandler { _, _ in
            .init(action: .accept, content: ["ok": .bool(true)])
        }
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let handle = try await client.startToolCall(
            name: "mrtr-progress",
            meta: Metadata(progressToken: .string("mrtr-tok"))
        )
        var updates: [ProgressNotification.Parameters] = []
        for await update in handle.progress {
            updates.append(update)
        }
        let result = try await handle.value
        #expect(result.content == [.text("complete")])
        #expect(updates.map(\.progress) == [1, 2])
        #expect(updates.map(\.message) == ["round-1", "round-2"])
    }
}
