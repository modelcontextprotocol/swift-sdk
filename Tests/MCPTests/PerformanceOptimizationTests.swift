import Foundation
import Testing

@testable import MCP

@Suite("Performance Optimizations", .timeLimit(.minutes(2)))
struct PerformanceOptimizationTests {
    // MARK: - TopLevelJSONScanner & Byte Scan

    @Test("Data.firstByteIndex(of:) matches firstIndex on empty, full, and non-zero startIndex slices")
    func firstByteIndexHandlesSlices() {
        let empty = Data()
        #expect(empty.firstByteIndex(of: 0x0A) == nil)

        let full = Data("hello\nworld\n".utf8)
        #expect(full.firstByteIndex(of: 0x0A) == 5)
        #expect(full.firstByteIndex(of: 0x7A) == nil)

        let slice = full[6...]
        #expect(slice.startIndex == 6)
        #expect(slice.firstByteIndex(of: 0x0A) == 11)
        #expect(slice.firstByteIndex(of: UInt8(ascii: "w")) == 6)
        #expect(slice.firstByteIndex(of: UInt8(ascii: "h")) == nil)
    }

    @Test("TopLevelJSONScanner scans clean requests, responses, and splices IDs accurately")
    func topLevelScannerAndSplice() throws {
        let requestJSON = Data(
            #"{"jsonrpc":"2.0","id":"req-1","method":"tools/call","params":{"name":"echo","arguments":{"text":"a\"b\\c"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                .utf8)
        let scanned = try #require(TopLevelJSONScanner.scan(requestJSON, inspectParams: true))
        #expect(scanned.jsonrpcIs2_0)
        #expect(scanned.id == .string("req-1"))
        #expect(scanned.method == "tools/call")
        #expect(scanned.paramsName == "echo")
        #expect(scanned.metaProtocolVersion == "2026-07-28")
        let idRange = try #require(scanned.idValueRange)

        let spliced = TopLevelJSONScanner.splice(requestJSON, range: idRange, with: MCPJSON.encodeID(.number(42)))
        let decoded = try JSONDecoder().decode(Value.self, from: spliced)
        #expect(decoded.objectValue?["id"] == .int(42))
        #expect(decoded.objectValue?["method"] == .string("tools/call"))

        // Splice on a non-zero startIndex Data slice.
        let prefixed = Data("XXXX".utf8) + requestJSON
        let sliced = prefixed[4...]
        let slicedScanned = try #require(TopLevelJSONScanner.scan(sliced))
        let slicedRange = try #require(slicedScanned.idValueRange)
        let respliced = TopLevelJSONScanner.splice(
            sliced, range: slicedRange, with: MCPJSON.encodeID(.string("quoted\"id\\1")))
        let resplicedDecoded = try JSONDecoder().decode(Value.self, from: respliced)
        #expect(resplicedDecoded.objectValue?["id"] == .string("quoted\"id\\1"))
    }

    @Test("TopLevelJSONScanner reads error.code and resultValueRange")
    func topLevelScannerResponses() throws {
        let errorJSON = Data(#"{"jsonrpc":"2.0","id":9,"error":{"code":-32601,"message":"not found"}}"#.utf8)
        let err = try #require(TopLevelJSONScanner.scan(errorJSON))
        #expect(err.jsonrpcIs2_0)
        #expect(err.id == .number(9))
        #expect(err.hasError)
        #expect(err.errorCode == -32601)

        let okJSON = Data(#"{"jsonrpc":"2.0","id":-7,"result":{"content":[{"type":"text","text":"ok\\"}]}}"#.utf8)
        let ok = try #require(TopLevelJSONScanner.scan(okJSON))
        #expect(ok.id == .number(-7))
        #expect(ok.hasResult)
        let range = try #require(ok.resultValueRange)
        let resultSlice = okJSON[range]
        #expect(String(decoding: resultSlice, as: UTF8.self) == #"{"content":[{"type":"text","text":"ok\\"}]}"#)
    }

    @Test(
        "TopLevelJSONScanner returns nil for duplicate keys, unescaped control chars, leading zeros, or overflow",
        arguments: [
            #"{"jsonrpc":"2.0","id":1,"method":"a","method":"b"}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"a","name":"b"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"a","io.modelcontextprotocol/protocolVersion":"b"}}}"#,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"a\":\"12345678\n9\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"a\":\"\t\"}}",
            #"{"jsonrpc":"2.0","id":1,"result":{"n":01}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":1e400}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{}} trailing"#,
            #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#,
        ])
    func topLevelScannerRejectsAmbiguousOrInvalid(_ json: String) {
        #expect(TopLevelJSONScanner.scan(Data(json.utf8), inspectParams: true) == nil)
    }

    // MARK: - HTTPRequest Header Lookup & SSEEvent Formatting

    @Test("HTTPRequest.value(forHeader:) and values(forHeader:) match case-insensitively and join deterministically")
    func httpRequestHeaderLookup() {
        let req = HTTPRequest(
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "x-custom": "lower",
                "X-Custom": "upper",
            ])
        #expect(req.value(forHeader: "content-type") == "application/json")
        #expect(req.value(forHeader: "CONTENT-TYPE") == "application/json")
        #expect(req.value(forHeader: "missing") == nil)
        // Deterministic key sort: "X-Custom" < "x-custom" in ASCII.
        #expect(req.value(forHeader: "X-CUSTOM") == "upper, lower")
        #expect(req.values(forHeader: "x-custom") == ["upper", "lower"])
    }

    @Test("SSEEvent.formatted() builds wire SSE bytes directly and splits multi-line data")
    func sseEventFormatting() throws {
        let priming = SSEEvent.priming(id: "g_1", retry: 3000).formatted()
        #expect(String(decoding: priming, as: UTF8.self) == "id: g_1\nretry: 3000\ndata: \n\n")

        let payload = Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8)
        let msg = SSEEvent.message(data: payload, id: "r_2").formatted()
        #expect(
            String(decoding: msg, as: UTF8.self)
                == "id: r_2\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n")

        // Pretty-printed / multi-line JSON (LF, CRLF, CR, and trailing LF) must emit one `data:` per line.
        let multiline = Data("{\n  \"jsonrpc\": \"2.0\",\r\n  \"id\": 1,\r  \"result\": {}\n}\n".utf8)
        let formattedMultiline = SSEEvent.message(data: multiline, id: "r_3").formatted()
        #expect(
            String(decoding: formattedMultiline, as: UTF8.self)
                == "id: r_3\nevent: message\ndata: {\ndata:   \"jsonrpc\": \"2.0\",\ndata:   \"id\": 1,\ndata:   \"result\": {}\ndata: }\ndata: \n\n")
        var parser = ServerSentEventParser()
        var parsed: [ServerSentEvent] = []
        try parser.consume(formattedMultiline) { parsed.append($0) }
        #expect(parsed.count == 1)
        #expect(parsed.first?.data == "{\n  \"jsonrpc\": \"2.0\",\n  \"id\": 1,\n  \"result\": {}\n}\n")
    }

    // MARK: - Chunked ServerSentEventParser

    @Test("ServerSentEventParser.consume(_:onEvent:) handles split CRLF, split BOM, empty chunks, and multi-event chunks")
    func chunkedSSEEdgeCases() throws {
        var parser = ServerSentEventParser()
        var events: [ServerSentEvent] = []

        // UTF-8 BOM split across chunks, followed by CRLF split across an empty chunk.
        let chunks: [Data] = [
            Data([0xEF]),
            Data([0xBB, 0xBF]),
            Data("id: 1\r".utf8),
            Data(),
            Data("\nevent: message\rdata: hello\r".utf8),
            Data("\n\r\ndata: line1\ndata: line2\n\nretry: 500\n\n".utf8),
        ]
        for chunk in chunks {
            try parser.consume(chunk) { events.append($0) }
        }
        #expect(parser.finish() == nil)
        #expect(
            events == [
                ServerSentEvent(id: "1", event: "message", data: "hello"),
                ServerSentEvent(data: "line1\nline2"),
                ServerSentEvent(data: "", retry: 500),
            ])
        #expect(events[0].dataBytes == Data("hello".utf8))
    }

    // MARK: - Direct Stateless Encoding Equivalence

    @Test("Direct stateless annotation matches StatelessRequests.annotate byte-for-byte")
    func directStatelessEncodingMatchesAnnotate() async throws {
        let serverInfo = Implementation(name: "test-srv", version: "1.2.3")
        let serverInfoValue = try Value(encoding: serverInfo)
        let cacheHint = CacheHint(timeToLive: .seconds(60), scope: .public)
        let sortedEncoder = MCPJSON.makeSortedEncoder()

        // CallTool.Result (complete + custom _meta)
        let toolResult = CallTool.Result(
            content: [.text("hello/world")],
            structuredContent: .object(["url": .string("https://example.com/a/b")]),
            meta: Metadata(fields: ["vendor/k": .string("v")]))
        let expectedTool = StatelessRequests.annotate(
            try Value(encoding: toolResult), method: CallTool.name, serverInfo: serverInfo,
            serverInfoValue: serverInfoValue, cacheHint: cacheHint)
        let box = RequestHandlerBox<Void> { (req: Request<CallTool>, _: Void) in
            Response(id: req.id, result: toolResult)
        }
        let reqData = try MCPJSON.makeEncoder().encode(
            CallTool.request(.init(name: "t"), id: 1))
        let outcome = try await box.callEncoding(
            rawData: reqData,
            request: nil,
            context: (),
            annotation: StatelessResponseAnnotation(
                serverInfo: serverInfo, serverInfoValue: serverInfoValue,
                method: CallTool.name, cacheHint: cacheHint, isCacheable: false))
        guard case .encoded(let encodedData) = outcome else {
            Issue.record("Expected direct .encoded response for CallTool.Result")
            return
        }
        let expectedWire = try sortedEncoder.encode(Response<AnyMethod>(id: 1, result: .success(expectedTool)))
        #expect(encodedData == expectedWire)

        // ReadResource.Result (cacheable, including negative cache hint clamping)
        let negHint = CacheHint(timeToLive: .milliseconds(-500), scope: .private)
        let resResult = ReadResource.Result(contents: [.text("body", uri: "file:///a")])
        let expectedRes = StatelessRequests.annotate(
            try Value(encoding: resResult), method: ReadResource.name, serverInfo: serverInfo,
            serverInfoValue: serverInfoValue, cacheHint: negHint)
        let resBox = RequestHandlerBox<Void> { (req: Request<ReadResource>, _: Void) in
            Response(id: req.id, result: resResult)
        }
        let resReqData = try MCPJSON.makeEncoder().encode(
            ReadResource.request(.init(uri: "file:///a"), id: 2))
        let resOutcome = try await resBox.callEncoding(
            rawData: resReqData,
            request: nil,
            context: (),
            annotation: StatelessResponseAnnotation(
                serverInfo: serverInfo, serverInfoValue: serverInfoValue,
                method: ReadResource.name, cacheHint: negHint, isCacheable: true))
        guard case .encoded(let encodedResData) = resOutcome else {
            Issue.record("Expected direct .encoded response for ReadResource.Result")
            return
        }
        let expectedResWire = try sortedEncoder.encode(Response<AnyMethod>(id: 2, result: .success(expectedRes)))
        #expect(encodedResData == expectedResWire)

        // GetPrompt.Result (non-cacheable + handler-supplied serverInfo precedence)
        let customServerInfo = Value.object(["name": .string("custom"), "version": .string("9.9")])
        let promptResult = GetPrompt.Result(
            messages: [.user(.text("hi"))],
            description: "desc",
            meta: Metadata(fields: [MetaKey.serverInfo: customServerInfo, "vendor/p": .int(7)]))
        let expectedPrompt = StatelessRequests.annotate(
            try Value(encoding: promptResult), method: GetPrompt.name, serverInfo: serverInfo,
            serverInfoValue: serverInfoValue, cacheHint: cacheHint)
        let promptBox = RequestHandlerBox<Void> { (req: Request<GetPrompt>, _: Void) in
            Response(id: req.id, result: promptResult)
        }
        let promptReqData = try MCPJSON.makeEncoder().encode(
            GetPrompt.request(.init(name: "p"), id: 3))
        let promptOutcome = try await promptBox.callEncoding(
            rawData: promptReqData,
            request: nil,
            context: (),
            annotation: StatelessResponseAnnotation(
                serverInfo: serverInfo, serverInfoValue: serverInfoValue,
                method: GetPrompt.name, cacheHint: cacheHint, isCacheable: false))
        guard case .encoded(let encodedPromptData) = promptOutcome else {
            Issue.record("Expected direct .encoded response for GetPrompt.Result")
            return
        }
        let expectedPromptWire = try sortedEncoder.encode(
            Response<AnyMethod>(id: 3, result: .success(expectedPrompt)))
        #expect(encodedPromptData == expectedPromptWire)

        // Input-required CallTool.Result (neither resultType "complete" nor cache hint added)
        let inputReqResult = CallTool.Result.inputRequired(
            .requests(["confirm": .elicitation(message: "Confirm?")], requestState: "tok-1"))
        let expectedInputReq = StatelessRequests.annotate(
            try Value(encoding: inputReqResult), method: CallTool.name, serverInfo: serverInfo,
            serverInfoValue: serverInfoValue, cacheHint: cacheHint)
        let inputReqBox = RequestHandlerBox<Void> { (req: Request<CallTool>, _: Void) in
            Response(id: req.id, result: inputReqResult)
        }
        let inputReqOutcome = try await inputReqBox.callEncoding(
            rawData: reqData,
            request: nil,
            context: (),
            annotation: StatelessResponseAnnotation(
                serverInfo: serverInfo, serverInfoValue: serverInfoValue,
                method: CallTool.name, cacheHint: cacheHint, isCacheable: false))
        guard case .encoded(let encodedInputReqData) = inputReqOutcome else {
            Issue.record("Expected direct .encoded response for inputRequired CallTool.Result")
            return
        }
        let expectedInputReqWire = try sortedEncoder.encode(
            Response<AnyMethod>(id: 1, result: .success(expectedInputReq)))
        #expect(encodedInputReqData == expectedInputReqWire)
    }

    @Test("TopLevelJSONScanner rejects malformed jsonrpc, invalid UTF-8, lone surrogates, and overflow")
    func scannerHardeningEdgeCases() throws {
        // Broken escape in "jsonrpc" must NOT fall through and consume the next token.
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"\1,"id":1,"result":{}}"#.utf8)) == nil)
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"\uD800""x","id":1,"result":{}}"#.utf8)) == nil)

        // Escaped keys return nil (safe fallback to JSONDecoder).
        #expect(TopLevelJSONScanner.scan(Data(#"{"\u0069d":1,"jsonrpc":"2.0","method":"ping"}"#.utf8)) == nil)

        // Invalid raw UTF-8 in value and in key returns nil.
        var badUTF8Value = Data(#"{"jsonrpc":"2.0","id":1,"result":""#.utf8)
        badUTF8Value.append(contentsOf: [0xFF, 0x22, 0x7D])
        #expect(TopLevelJSONScanner.scan(badUTF8Value) == nil)

        var overlongUTF8 = Data(#"{"jsonrpc":"2.0","id":1,"result":""#.utf8)
        overlongUTF8.append(contentsOf: [0xC0, 0xAF, 0x22, 0x7D])
        #expect(TopLevelJSONScanner.scan(overlongUTF8) == nil)

        var badUTF8Key = Data(#"{"jsonrpc":"2.0",""#.utf8)
        badUTF8Key.append(contentsOf: [0xE2, 0x82, 0x22, 0x3A, 0x31, 0x7D])
        #expect(TopLevelJSONScanner.scan(badUTF8Key) == nil)

        // Valid multi-byte UTF-8 (accented, CJK, 4-byte emoji) scans cleanly.
        let validUTF8 = Data(#"{"jsonrpc":"2.0","id":"café-日本語-🚀","method":"ping","params":{"_meta":{"k":"🎉"}}}"#.utf8)
        let scannedUTF8 = try #require(TopLevelJSONScanner.scan(validUTF8, inspectParams: true))
        #expect(scannedUTF8.id == .string("café-日本語-🚀"))
        let metaRange = try #require(scannedUTF8.paramsMetaRange)
        #expect(String(decoding: validUTF8[metaRange], as: UTF8.self) == #"{"k":"🎉"}"#)

        // Lone UTF-16 surrogates return nil; valid surrogate pair scans cleanly.
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"2.0","id":1,"result":"\uD800"}"#.utf8)) == nil)
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"2.0","id":1,"result":"\uDFFF"}"#.utf8)) == nil)
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"2.0","id":1,"result":"\uD800\u0041"}"#.utf8)) == nil)
        let validPair = Data(#"{"jsonrpc":"2.0","id":1,"result":"\uD83D\uDE00"}"#.utf8)
        #expect(TopLevelJSONScanner.scan(validPair)?.hasResult == true)

        // Extreme exponents fall back to Foundation; normal exponents stay on the fast path.
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"2.0","id":1,"params":{"x":20e307}}"#.utf8)) == nil)
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"2.0","id":1,"params":{"x":100e307}}"#.utf8)) == nil)
        #expect(TopLevelJSONScanner.scan(Data(#"{"jsonrpc":"2.0","id":1,"params":{"x":1e100}}"#.utf8)) != nil)

        // Many escapes in a single large string (including escaped backslash right before closing quote).
        let manyEscapes = String(repeating: #"line\nwith\\slash\"and\u0041"#, count: 2_000) + #"\\"#
        let escapedPayload = Data("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"text\":\"\(manyEscapes)\"}}".utf8)
        let scannedEscaped = try #require(TopLevelJSONScanner.scan(escapedPayload))
        #expect(scannedEscaped.id == .number(7))
        #expect(scannedEscaped.hasResult)
    }

    @Test("MetaMergingParameters merges outer and own _meta without clobbering own fields")
    func metaMergingParametersPrecedence() throws {
        let outer = Metadata(fields: [
            "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
            "shared": .string("outer"),
        ])
        let callParams = CallTool.Parameters(
            name: "echo",
            arguments: ["a": .int(1)],
            meta: Metadata(fields: ["shared": .string("own"), "ownOnly": .bool(true)]))
        let callReq = Request<CallTool>(id: 1, method: CallTool.name, params: callParams, meta: outer)
        let callData = try MCPJSON.makeEncoder().encode(callReq)
        let decodedCall = try JSONDecoder().decode(Request<CallTool>.self, from: callData)
        #expect(decodedCall.params.meta?["io.modelcontextprotocol/protocolVersion"] == .string("2026-07-28"))
        #expect(decodedCall.params.meta?["shared"] == .string("own"))
        #expect(decodedCall.params.meta?["ownOnly"] == .bool(true))

        let readParams = ReadResource.Parameters(uri: "file:///x")
        let readReq = Request<ReadResource>(id: 2, method: ReadResource.name, params: readParams, meta: outer)
        let readData = try MCPJSON.makeEncoder().encode(readReq)
        let decodedRead = try JSONDecoder().decode(Request<ReadResource>.self, from: readData)
        #expect(decodedRead.meta?["shared"] == .string("outer"))
        #expect(decodedRead.params.uri == "file:///x")
    }

    @Test("HTTPRequest header lookup matches non-ASCII length-changing case folding")
    func httpRequestNonASCIICaseFolding() {
        let req = HTTPRequest(method: "POST", headers: ["\u{212A}-Custom": "val1", "Accept": "application/json"])
        #expect(req.value(forHeader: "k-custom") == "val1")
        #expect(req.value(forHeader: "accept") == "application/json")
        #expect(req.value(forHeader: "missing") == nil)
    }

    // MARK: - ToolRegistry O(1) Header Annotation Tracking

    @Test("ToolRegistry tracks x-mcp-header annotations across add, replace, and remove")
    func toolRegistryHeaderTracking() {
        var registry = ToolRegistry()
        #expect(!registry.hasAnyHeaderAnnotations)

        let plain = Tool(name: "plain", description: nil, inputSchema: .object(["type": .string("object")]))
        _ = registry.register(plain) { _, _, _ in .init(content: []) }
        #expect(!registry.hasAnyHeaderAnnotations)

        let withHeader = Tool(
            name: "routed",
            description: nil,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "region": .object([
                        "type": .string("string"),
                        "x-mcp-header": .string("Mcp-Param-Region"),
                    ])
                ]),
            ]))
        _ = registry.register(withHeader) { _, _, _ in .init(content: []) }
        #expect(registry.hasAnyHeaderAnnotations)
        if case .valid(let params)? = registry.toolInfo(named: "routed")?.headers {
            #expect(params.count == 1)
        } else {
            Issue.record("Expected valid header parameters for routed tool")
        }

        // Replacing the annotated tool with a plain tool drops hasAnyHeaderAnnotations back to false.
        let replaced = Tool(name: "routed", description: nil, inputSchema: .object(["type": .string("object")]))
        _ = registry.register(replaced) { _, _, _ in .init(content: []) }
        #expect(!registry.hasAnyHeaderAnnotations)

        // Invalid annotation sets hasAnyHeaderAnnotations to true until removed.
        let invalid = Tool(
            name: "bad",
            description: nil,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "x": .object([
                        "type": .string("string"),
                        "x-mcp-header": .string("bad header name"),
                    ])
                ]),
            ]))
        _ = registry.register(invalid) { _, _, _ in .init(content: []) }
        #expect(registry.hasAnyHeaderAnnotations)
        if case .invalid? = registry.toolInfo(named: "bad")?.headers {
            // expected
        } else {
            Issue.record("Expected invalid header annotation")
        }
        let removed = registry.remove(named: "bad")
        #expect(removed)
        #expect(!registry.hasAnyHeaderAnnotations)
    }

    @Test("Underflowing numbers cannot bypass Mcp-Param header validation or taskSupport enforcement")
    func testUnderflowingNumberDoesNotBypassHeaderOrTaskGates() async throws {
        // 1. Stateless HTTP server with x-mcp-header tool: request missing Mcp-Param-Region
        //    and carrying an extra ignored field `"ignored": 1e-324` MUST be rejected without
        //    invoking the tool handler.
        actor InvocationFlag {
            var called = false
            func mark() { called = true }
        }
        let headerFlag = InvocationFlag()
        let headerServer = Server(
            info: .init(name: "header-gate", version: "1.0"),
            capabilities: .init(tools: .init()),
            configuration: .init(protocolVersions: Version.stateless))
        let routedTool = Tool(
            name: "route",
            description: "Routed tool",
            inputSchema: [
                "type": "object",
                "properties": ["region": ["type": "string", "x-mcp-header": "Region"]],
            ])
        await headerServer.addTool(routedTool) { _, _ in
            await headerFlag.mark()
            return .init(content: [.text("ran")])
        }
        let transport = StatelessHTTPServerTransport()
        try await headerServer.start(transport: transport)
        defer { Task { await headerServer.stop() } }

        let metaJSON =
            #""io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"c","version":"1.0"},"io.modelcontextprotocol/clientCapabilities":{}"#
        for badNumber in ["1e-324", "1e-1000", "1e400"] {
            let body = Data(
                #"{"jsonrpc":"2.0","id":"bypass","method":"tools/call","params":{"name":"route","arguments":{"region":"us"},"ignored":\#(badNumber),"_meta":{\#(metaJSON)}}}"#
                    .utf8)
            let httpReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                    "Mcp-Protocol-Version": "2026-07-28",
                    "Mcp-Method": "tools/call",
                    "Mcp-Name": "route",
                ],
                body: body)
            let httpResp = await transport.handleRequest(httpReq)
            #expect(httpResp.statusCode == 400, "Expected HTTP 400 for badNumber=\(badNumber)")
            #expect(!(await headerFlag.called), "Tool handler must not run for badNumber=\(badNumber)")
        }

        // 2. Task-required tool over InMemoryTransport: request carrying `"ignored": 1e-324` / `1e400`
        //    MUST be rejected without invoking the tool handler.
        let taskFlag = InvocationFlag()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let taskServer = Server(
            info: .init(name: "task-gate", version: "1.0"),
            capabilities: .init(tools: .init()))
        await taskServer.serveTasks(with: TaskManager())
        let taskRequiredTool = Tool(
            name: "long_job",
            description: "Requires task",
            inputSchema: ["type": "object"],
            execution: .init(taskSupport: .required))
        await taskServer.addTool(taskRequiredTool) { _, _ in
            await taskFlag.mark()
            return .init(content: [.text("ran")])
        }
        try await taskServer.start(transport: serverTransport)
        try await clientTransport.connect()
        defer {
            Task {
                await clientTransport.disconnect()
                await taskServer.stop()
            }
        }

        let taskStream = await clientTransport.receive()
        var taskIterator = taskStream.makeAsyncIterator()
        for (offset, badNumber) in ["1e-324", "1e400"].enumerated() {
            let rawCall = Data(
                #"{"jsonrpc":"2.0","id":\#(99 + offset),"method":"tools/call","params":{"name":"long_job","arguments":{},"ignored":\#(badNumber),"_meta":{\#(metaJSON)}}}"#
                    .utf8)
            try await clientTransport.send(rawCall)

            let reply = try #require(try await taskIterator.next())
            let response = try JSONDecoder().decode(Response<AnyMethod>.self, from: reply)
            if case .success = response.result {
                Issue.record("Expected JSON-RPC error response for badNumber=\(badNumber), got success")
            }
            #expect(!(await taskFlag.called))
        }
    }

    @Test("Server.decodeFastRequest fails closed on unparseable params._meta and tracks paramsMaterialized")
    func testDecodeFastRequestFailsClosedOnUnparseableMeta() throws {
        let decoder = JSONDecoder()

        // Unparseable `_meta` slice must return nil (falling back to the slow path) rather
        // than returning a Request with `meta == nil`.
        let badMetaPrefix = #"{"jsonrpc":"2.0","id":101,"method":"tools/call","params":{"name":"t","_meta":"#
        let badMetaSlice = #"{"bad":1e400}"#
        let badPayload = Data((badMetaPrefix + badMetaSlice + "}}").utf8)
        let badStart = badMetaPrefix.utf8.count
        let badRange = badStart..<(badStart + badMetaSlice.utf8.count)
        let badResult = Server.decodeFastRequest(
            badPayload, id: 101, method: CallTool.name, paramsMetaRange: badRange, decoder: decoder)
        #expect(badResult == nil)

        // Valid `_meta` slice decodes metadata and marks paramsMaterialized = false.
        let goodMetaSlice = #"{"progressToken":"tok-1"}"#
        let goodPayload = Data((badMetaPrefix + goodMetaSlice + "}}").utf8)
        let goodRange = badStart..<(badStart + goodMetaSlice.utf8.count)
        let goodResult = try #require(
            Server.decodeFastRequest(
                goodPayload, id: 101, method: CallTool.name, paramsMetaRange: goodRange, decoder: decoder))
        #expect(!goodResult.paramsMaterialized)
        #expect(goodResult.request.params == .null)
        #expect(goodResult.request.meta?.progressToken == .string("tok-1"))

        // `initialize` decodes full params immediately and marks paramsMaterialized = true.
        let initPayload = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1.0"}}}"#
                .utf8)
        let initResult = try #require(
            Server.decodeFastRequest(
                initPayload, id: 1, method: Initialize.name, paramsMetaRange: nil, decoder: decoder))
        #expect(initResult.paramsMaterialized)
        #expect(initResult.request.params.objectValue?["protocolVersion"]?.stringValue == "2025-11-25")
    }

    @Test("Server and Client accept UTF-8 BOM-prefixed JSON-RPC batch requests and responses")
    func bomPrefixedBatchesWorkEndToEnd() async throws {
        let bom = Data([0xEF, 0xBB, 0xBF])

        // 1. Server receives a UTF-8 BOM-prefixed batch request and replies with a batch response.
        let (rawClient, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "bom-srv", version: "1.0"))
        try await server.start(transport: serverTransport)
        try await rawClient.connect()
        defer {
            Task {
                await rawClient.disconnect()
                await server.stop()
            }
        }

        let batchRequest = bom + Data(#"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#.utf8)
        try await rawClient.send(batchRequest)
        let replyStream = await rawClient.receive()
        var replyData: Data?
        for try await incoming in replyStream {
            replyData = incoming
            break
        }
        let replies = try JSONDecoder().decode([Response<AnyMethod>].self, from: try #require(replyData))
        #expect(replies.count == 2)
        #expect(Set(replies.map(\.id)) == [.number(1), .number(2)])

        // 2. Client receives a UTF-8 BOM-prefixed batch response and delivers the pending ping reply.
        let (clientTransport, rawServer) = InMemoryTransport.makePair()
        try await rawServer.connect()
        let client = Client(info: .init(name: "bom-cli", version: "1.0"), configuration: .handshake)
        let responder = Task {
            let incoming = await rawServer.receive()
            var iter = incoming.makeAsyncIterator()
            // Answer initialize
            if let initData = try await iter.next(),
                let initReq = try? JSONDecoder().decode(Request<AnyMethod>.self, from: initData)
            {
                let initResp = Initialize.response(
                    id: initReq.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "bom-srv", version: "1.0")))
                try await rawServer.send(MCPJSON.makeEncoder().encode(initResp))
            }
            // Wait for ping (skipping notifications/initialized) and reply with a BOM-prefixed batch response
            while let msgData = try await iter.next() {
                if let req = try? JSONDecoder().decode(Request<AnyMethod>.self, from: msgData),
                    req.method == Ping.name
                {
                    let pingResp = try MCPJSON.makeEncoder().encode(Ping.response(id: req.id, result: .init()))
                    try await rawServer.send(bom + Data("[".utf8) + pingResp + Data("]".utf8))
                    break
                }
            }
        }
        defer {
            responder.cancel()
            Task {
                await client.disconnect()
                await rawServer.disconnect()
            }
        }

        _ = try await client.connect(transport: clientTransport)
        try await client.ping()
        try await responder.value
    }

    @Test("Data(lenientBase64Encoded:) compacts whitespace-heavy inputs and returns empty Data for whitespace-only")
    func lenientBase64CompactsOversizedBackingStorage() {
        let spaces = String(repeating: " ", count: 32_768)
        let decoded = Data(lenientBase64Encoded: spaces + "aGk=" + spaces)
        #expect(decoded == Data("hi".utf8))

        let emptyDecoded = Data(lenientBase64Encoded: spaces)
        #expect(emptyDecoded == Data())
    }

    // MARK: - Wave C: MetaMergingParameters & StatelessDirectEncodable Golden Parity

    @Test("Every MetaMergingParameters conformance encodes byte-identically to Value-based _meta merging")
    func metaMergingParametersGoldenWireParity() throws {
        let sortedEncoder = MCPJSON.makeSortedEncoder()
        let unsortedEncoder = MCPJSON.makeEncoder()
        let outerMeta = Metadata(fields: [
            MetaKey.protocolVersion: .string("2026-07-28"),
            "vendor.example/outer": .string("from-outer"),
            "vendor.example/shared": .string("outer-value"),
        ])

        struct FastBox<T: MetaMergingParameters>: Encodable {
            let params: T
            let meta: Metadata
            func encode(to encoder: any Encoder) throws {
                try params.encode(to: encoder, mergingMeta: meta)
            }
        }

        func assertMatchesReference<P: MetaMergingParameters & Encodable>(_ params: P, label: String) throws {
            let fastBytes = try sortedEncoder.encode(FastBox(params: params, meta: outerMeta))
            let unsortedFastBytes = try unsortedEncoder.encode(FastBox(params: params, meta: outerMeta))

            // Reference implementation matching Messages.swift `mergingMeta(_:into:)`.
            var object: [String: Value]
            switch try Value(encoding: params) {
            case .object(let fields): object = fields
            case .null: object = [:]
            default:
                Issue.record("Expected object encoding for \(label)")
                return
            }
            if params is any PlainObjectMetaParameters {
                #expect(
                    object["_meta"] == nil,
                    "\(label) conforms to PlainObjectMetaParameters but encodes its own _meta; use MutableMetaParameters")
            }
            var merged = outerMeta.fields
            if case .object(let own) = object["_meta"] {
                merged.merge(own) { _, own in own }
            }
            object["_meta"] = .object(merged)
            let expectedValue = Value.object(object)
            let refBytes = try sortedEncoder.encode(expectedValue)

            #expect(
                String(decoding: fastBytes, as: UTF8.self) == String(decoding: refBytes, as: UTF8.self),
                "Wire mismatch for \(label)")
            // Also verify unsorted MCPJSON.makeEncoder() (used by Client in production) emits valid,
            // duplicate-free JSON decoding to the identical Value.
            #expect(
                MCPJSON.parseValue(unsortedFastBytes) == expectedValue,
                "Unsorted wire mismatch for \(label)")
        }

        try assertMatchesReference(Empty(), label: "Empty")
        try assertMatchesReference(ListTools.Parameters(), label: "ListTools.Parameters(nil)")
        try assertMatchesReference(ListTools.Parameters(cursor: "c1"), label: "ListTools.Parameters(cursor)")
        try assertMatchesReference(ListResources.Parameters(), label: "ListResources.Parameters(nil)")
        try assertMatchesReference(ListResources.Parameters(cursor: "c2"), label: "ListResources.Parameters(cursor)")
        try assertMatchesReference(ListResourceTemplates.Parameters(), label: "ListResourceTemplates.Parameters(nil)")
        try assertMatchesReference(
            ListResourceTemplates.Parameters(cursor: "c3"), label: "ListResourceTemplates.Parameters(cursor)")
        try assertMatchesReference(ListPrompts.Parameters(), label: "ListPrompts.Parameters(nil)")
        try assertMatchesReference(ListPrompts.Parameters(cursor: "c4"), label: "ListPrompts.Parameters(cursor)")
        let sampleInputResponses: [String: InputResponse] = [
            "r1": .roots(ListRoots.Result(roots: [Root(uri: "file:///workspace", name: "w")])),
        ]
        try assertMatchesReference(
            GetPrompt.Parameters(
                name: "greet",
                arguments: ["who": "world"],
                inputResponses: sampleInputResponses,
                requestState: "st-1"),
            label: "GetPrompt.Parameters")
        try assertMatchesReference(
            Complete.Parameters(
                reference: .prompt(named: "greet"),
                argument: .init(name: "who", value: "w"),
                context: .init(arguments: ["lang": "en"])),
            label: "Complete.Parameters(full)")
        try assertMatchesReference(
            Complete.Parameters(reference: .resource(uri: "file:///a"), argument: .init(name: "p", value: "")),
            label: "Complete.Parameters(minimal)")
        try assertMatchesReference(
            SubscribeToResource.Parameters(
                uri: "file:///x",
                meta: Metadata(fields: ["vendor.example/shared": .string("own-wins")])),
            label: "SubscribeToResource.Parameters(conflict)")
        try assertMatchesReference(
            UnsubscribeFromResource.Parameters(uri: "file:///x"), label: "UnsubscribeFromResource.Parameters")
        try assertMatchesReference(ListSkills.Parameters(cursor: "s1"), label: "ListSkills.Parameters")
        try assertMatchesReference(GetSkill.Parameters(uri: "skill://a/SKILL.md"), label: "GetSkill.Parameters")
        try assertMatchesReference(
            ReadResourceDirectory.Parameters(uri: "skill://a", cursor: "d1"),
            label: "ReadResourceDirectory.Parameters")
        try assertMatchesReference(GetTask.Parameters(taskID: "task-1"), label: "GetTask.Parameters")
        try assertMatchesReference(CancelTask.Parameters(taskID: "task-2"), label: "CancelTask.Parameters")
        try assertMatchesReference(
            ReadResource.Parameters(
                uri: "file:///r",
                inputResponses: sampleInputResponses,
                requestState: "st-r"),
            label: "ReadResource.Parameters")
        try assertMatchesReference(
            CallTool.Parameters(
                name: "compute",
                arguments: ["x": .int(7)],
                meta: Metadata(fields: ["vendor.example/shared": .string("own-wins")]),
                inputResponses: sampleInputResponses,
                requestState: "st-c"),
            label: "CallTool.Parameters")
        try assertMatchesReference(
            UpdateTask.Parameters(taskID: "task-3", inputResponses: sampleInputResponses),
            label: "UpdateTask.Parameters")

        // Verify production Request<M>.encode(to:) via unsorted MCPJSON.makeEncoder() across
        // PlainObjectMetaParameters (ListTools), MutableMetaParameters (CallTool), and Empty (Ping).
        let listReqData = try unsortedEncoder.encode(
            Request<ListTools>(
                id: .number(1), method: ListTools.name, params: ListTools.Parameters(cursor: "c1"), meta: outerMeta))
        let listScanned = try #require(TopLevelJSONScanner.scan(listReqData, inspectParams: true))
        #expect(listScanned.method == ListTools.name)
        #expect(listScanned.metaProtocolVersion == "2026-07-28")
        #expect(try JSONDecoder().decode(Request<ListTools>.self, from: listReqData).params.cursor == "c1")

        let callReqData = try unsortedEncoder.encode(
            Request<CallTool>(
                id: .number(2),
                method: CallTool.name,
                params: CallTool.Parameters(
                    name: "compute",
                    arguments: ["x": .int(7)],
                    meta: Metadata(fields: ["vendor.example/shared": .string("own-wins")])),
                meta: outerMeta))
        let callScanned = try #require(TopLevelJSONScanner.scan(callReqData, inspectParams: true))
        #expect(callScanned.paramsName == "compute")
        #expect(callScanned.metaProtocolVersion == "2026-07-28")
        let decodedCall = try #require(MCPJSON.parseCallToolRequest(callReqData))
        #expect(decodedCall.params.meta?["vendor.example/shared"] == Value.string("own-wins"))
        #expect(decodedCall.params.meta?["vendor.example/outer"] == Value.string("from-outer"))

        let pingReqData = try unsortedEncoder.encode(
            Request<Ping>(id: .number(3), method: Ping.name, params: Empty(), meta: outerMeta))
        let pingScanned = try #require(TopLevelJSONScanner.scan(pingReqData, inspectParams: true))
        #expect(pingScanned.method == Ping.name)
        #expect(pingScanned.metaProtocolVersion == "2026-07-28")
    }

    @Test("Every StatelessDirectEncodable conformance encodes byte-identically to StatelessRequests.annotate")
    func statelessDirectEncodableGoldenWireParity() throws {
        let sortedEncoder = MCPJSON.makeSortedEncoder()
        let serverInfo = Implementation(name: "parity-server", version: "1.0.0")
        let serverInfoValue = try Value(encoding: serverInfo)
        let serverInfoMeta = Metadata(fields: [MetaKey.serverInfo: serverInfoValue])
        let defaultHint = CacheHint(timeToLive: .seconds(60), scope: .public)
        let customMeta = Metadata(fields: ["vendor.example/tag": .string("abc")])
        let overrideInfoMeta = Metadata(fields: [
            MetaKey.serverInfo: try Value(encoding: Implementation(name: "custom", version: "2.0"))
        ])

        struct DirectBox<R: StatelessDirectEncodable>: Encodable {
            let result: R
            let serverInfoValue: Value?
            let serverInfoMeta: Metadata?
            let cacheHint: CacheHint?
            func encode(to encoder: any Encoder) throws {
                try result.encodeWithStatelessAnnotation(
                    to: encoder,
                    serverInfoValue: serverInfoValue,
                    serverInfoMeta: serverInfoMeta,
                    cacheHint: cacheHint)
            }
        }

        func assertParity<R: StatelessDirectEncodable>(
            _ result: R, method: String, label: String
        ) throws {
            let isCacheable = StatelessRequests.cacheableMethods.contains(method)
            let directBytes = try sortedEncoder.encode(
                DirectBox(
                    result: result,
                    serverInfoValue: serverInfoValue,
                    serverInfoMeta: serverInfoMeta,
                    cacheHint: isCacheable ? defaultHint : nil))
            let refValue = StatelessRequests.annotate(
                try Value(encoding: result),
                method: method,
                serverInfo: serverInfo,
                serverInfoValue: serverInfoValue,
                cacheHint: defaultHint)
            let refBytes = try sortedEncoder.encode(refValue)
            #expect(
                String(decoding: directBytes, as: UTF8.self) == String(decoding: refBytes, as: UTF8.self),
                "Stateless annotation mismatch for \(label)")
        }

        try assertParity(Empty(), method: "custom/empty", label: "Empty")
        for (tag, meta) in [("nilMeta", nil as Metadata?), ("customMeta", customMeta), ("overrideInfo", overrideInfoMeta)] {
            try assertParity(
                CallTool.Result(content: [.text("ok")], meta: meta),
                method: CallTool.name, label: "CallTool.Result(\(tag))")
            try assertParity(
                ListTools.Result(tools: [Tool(name: "t", inputSchema: ["type": "object"])], meta: meta),
                method: ListTools.name, label: "ListTools.Result(\(tag))")
            try assertParity(
                ListTools.Result(tools: [], meta: meta, timeToLive: .seconds(5), cacheScope: .private),
                method: ListTools.name, label: "ListTools.Result(explicitCache,\(tag))")
            try assertParity(
                ListTools.Result(tools: [], meta: meta, timeToLive: .seconds(5), cacheScope: nil),
                method: ListTools.name, label: "ListTools.Result(ttlOnly,\(tag))")
            try assertParity(
                ListTools.Result(tools: [], meta: meta, timeToLive: nil, cacheScope: .private),
                method: ListTools.name, label: "ListTools.Result(scopeOnly,\(tag))")
            try assertParity(
                ListResources.Result(resources: [Resource(name: "r", uri: "file:///r")], meta: meta),
                method: ListResources.name, label: "ListResources.Result(\(tag))")
            try assertParity(
                ListResourceTemplates.Result(
                    templates: [Resource.Template(uriTemplate: "file:///{id}", name: "tpl")], meta: meta),
                method: ListResourceTemplates.name, label: "ListResourceTemplates.Result(\(tag))")
            try assertParity(
                ReadResource.Result(contents: [.text("hi", uri: "file:///r")], meta: meta),
                method: ReadResource.name, label: "ReadResource.Result(\(tag))")
            try assertParity(
                ListPrompts.Result(prompts: [Prompt(name: "p")], meta: meta),
                method: ListPrompts.name, label: "ListPrompts.Result(\(tag))")
            try assertParity(
                GetPrompt.Result(messages: [.user("hi")], meta: meta),
                method: GetPrompt.name, label: "GetPrompt.Result(\(tag))")
            try assertParity(
                Complete.Result(completion: .init(values: ["a", "b"], total: 2, hasMore: false), meta: meta),
                method: Complete.name, label: "Complete.Result(\(tag))")
            try assertParity(
                DiscoverServer.Result(
                    supportedVersions: ["2026-07-28"], capabilities: .init(), instructions: "hi", meta: meta),
                method: DiscoverServer.name, label: "DiscoverServer.Result(\(tag))")
            try assertParity(
                ListSkills.Result(skills: [], nextCursor: "n", meta: meta),
                method: ListSkills.name, label: "ListSkills.Result(\(tag))")
            try assertParity(
                GetSkill.Result(
                    skill: Skill(
                        uri: "skill://a/SKILL.md",
                        frontmatter: ["name": "a", "description": "desc"],
                        resources: .manifest([])),
                    meta: meta),
                method: GetSkill.name, label: "GetSkill.Result(\(tag))")
            try assertParity(
                ReadResourceDirectory.Result(resources: [], meta: meta),
                method: ReadResourceDirectory.name, label: "ReadResourceDirectory.Result(\(tag))")
            try assertParity(
                UpdateTask.Result(meta: meta), method: UpdateTask.name, label: "UpdateTask.Result(\(tag))")
            try assertParity(
                SubscribeToResource.Result(meta: meta),
                method: SubscribeToResource.name, label: "SubscribeToResource.Result(\(tag))")
            try assertParity(
                UnsubscribeFromResource.Result(meta: meta),
                method: UnsubscribeFromResource.name, label: "UnsubscribeFromResource.Result(\(tag))")
        }

        // Cover `.inputRequired` branches on `GetPrompt.Result` and `ReadResource.Result`
        // plus `serverInfoMeta: nil` fallback path in `applyStatelessServerInfo`.
        let inputRequests: [String: InputRequest] = [
            "r1": .listRoots(),
        ]
        try assertParity(
            GetPrompt.Result.inputRequired(.requests(inputRequests, requestState: "st-p")),
            method: GetPrompt.name, label: "GetPrompt.Result(inputRequired)")
        try assertParity(
            ReadResource.Result.inputRequired(.requests(inputRequests, requestState: "st-r")),
            method: ReadResource.name, label: "ReadResource.Result(inputRequired)")

        // Cover `CallTool.Result.creating(...)` task-creation branches (v2 and v1).
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let v2Snapshot = TaskSnapshot(taskID: "task-v2", status: .working, createdAt: now, timeToLive: .seconds(30))
        try assertParity(
            CallTool.Result.creating(v2Snapshot),
            method: CallTool.name, label: "CallTool.Result(creating v2)")
        var v1Snapshot = TaskSnapshot(taskID: "task-v1", status: .working, createdAt: now, timeToLive: .seconds(30))
        v1Snapshot.generation = .v1
        try assertParity(
            CallTool.Result.creating(v1Snapshot),
            method: CallTool.name, label: "CallTool.Result(creating v1)")

        let uncachedMetaBytes = try sortedEncoder.encode(
            DirectBox(
                result: Empty(),
                serverInfoValue: serverInfoValue,
                serverInfoMeta: nil,
                cacheHint: nil))
        let refEmptyBytes = try sortedEncoder.encode(
            StatelessRequests.annotate(
                try Value(encoding: Empty()),
                method: "custom/empty",
                serverInfo: serverInfo,
                serverInfoValue: serverInfoValue,
                cacheHint: defaultHint))
        #expect(String(decoding: uncachedMetaBytes, as: UTF8.self) == String(decoding: refEmptyBytes, as: UTF8.self))

        var nilMeta: Metadata?
        applyStatelessServerInfo(value: nil, cachedMeta: nil, to: &nilMeta)
        #expect(nilMeta == nil)
    }

    @Test("HeaderlessTransport skips HTTP headers on bare InMemoryTransport but preserves them on TransportWrapper")
    func headerlessTransportVsWrapper() async throws {
        actor RecordingHeaderlessTransport: TransportWrapper, HeaderlessTransport {
            nonisolated let wrapped: any Transport
            private(set) var recordedHeaders: [[String: String]] = []

            init(_ wrapped: InMemoryTransport) {
                self.wrapped = wrapped
            }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                recordedHeaders.append(options.headers)
                try await wrapped.send(data, options: options)
            }
        }

        actor RecordingWrapper: TransportWrapper {
            nonisolated let wrapped: any Transport
            private(set) var recordedHeaders: [[String: String]] = []

            init(_ wrapped: InMemoryTransport) {
                self.wrapped = wrapped
            }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                recordedHeaders.append(options.headers)
                try await wrapped.send(data, options: options)
            }
        }

        // 1. Connect Client to a HeaderlessTransport and verify outgoing HTTP headers are empty.
        let (ct1, st1) = InMemoryTransport.makePair()
        #expect(!ct1.consumesHTTPHeaders)
        let headerlessSpy = RecordingHeaderlessTransport(ct1)
        #expect(!headerlessSpy.consumesHTTPHeaders)

        let server1 = Server(info: .init(name: "hdr-srv-1", version: "1.0"), capabilities: .init(tools: .init()))
        await server1.setHandler(for: CallTool.self) { params, _ in .init(content: [.text(params.name)]) }
        try await server1.start(transport: st1)

        let client = Client(
            info: .init(name: "hdr-cli", version: "1.0"),
            configuration: .init(discoveryTimeout: nil))
        defer {
            Task {
                await client.disconnect()
                await server1.stop()
            }
        }

        _ = try await client.connect(transport: headerlessSpy)
        _ = try await client.callTool(name: "echo")
        try await client.notify(CancelledNotification.message(.init(requestID: .number(999), reason: "test")))
        let headerlessRecorded = await headerlessSpy.recordedHeaders
        #expect(!headerlessRecorded.isEmpty)
        #expect(headerlessRecorded.allSatisfy { $0.isEmpty })

        // 2. Disconnect and reconnect the same Client to a TransportWrapper and verify SEP-2243 headers resume.
        await client.disconnect()
        await server1.stop()

        let (ct2, st2) = InMemoryTransport.makePair()
        let wrapper = RecordingWrapper(ct2)
        #expect(wrapper.consumesHTTPHeaders)
        let server2 = Server(info: .init(name: "hdr-srv-2", version: "1.0"), capabilities: .init(tools: .init()))
        await server2.setHandler(for: CallTool.self) { params, _ in .init(content: [.text(params.name)]) }
        try await server2.start(transport: st2)
        defer { Task { await server2.stop() } }

        _ = try await client.connect(transport: wrapper)
        _ = try await client.callTool(name: "echo")
        try await client.notify(CancelledNotification.message(.init(requestID: .number(999), reason: "test")))

        let wrapperRecorded = await wrapper.recordedHeaders
        #expect(wrapperRecorded.contains {
            $0[HTTPHeaderName.mcpMethod] == CallTool.name && $0[HTTPHeaderName.mcpName] == "echo"
        })
        #expect(wrapperRecorded.contains {
            $0[HTTPHeaderName.mcpMethod] == CancelledNotification.name
        })
    }

    @available(*, deprecated)
    @Test("Client caches stateless base _meta and invalidates when logLevel, custom _meta, or reconnect change")
    func clientRequestMetaCacheInvalidation() async throws {
        actor MetaRecorder {
            var seen: [(logLevel: LogLevel?, custom: String?)] = []
            func record(logLevel: LogLevel?, custom: String?) {
                seen.append((logLevel, custom))
            }
        }
        let recorder = MetaRecorder()
        let (ct, st) = InMemoryTransport.makePair()
        let server = Server(
            info: .init(name: "meta-srv", version: "1.0"),
            capabilities: .init(logging: .init(), tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            await recorder.record(
                logLevel: context.logLevel,
                custom: context.meta?["vendor.example/custom"]?.stringValue)
            return .init(content: [.text("ok")])
        }
        try await server.start(transport: st)
        let client = Client(
            info: .init(name: "meta-cli", version: "1.0"),
            configuration: .init(discoveryTimeout: nil))
        defer {
            Task {
                await client.disconnect()
                await server.stop()
            }
        }
        _ = try await client.connect(transport: ct)

        _ = try await client.callTool(name: "ping")
        _ = try await client.callTool(name: "ping")
        try await client.setLoggingLevel(.debug)
        _ = try await client.callTool(name: "ping")
        try await client.setLoggingLevel(.error)
        _ = try await client.callTool(
            name: "ping",
            meta: Metadata(fields: ["vendor.example/custom": .string("kept")]))
        // Follow-up request with nil custom _meta confirms cached base _meta was not polluted.
        _ = try await client.callTool(name: "ping")
        // Caller-supplied _meta overrides a cached base key.
        _ = try await client.callTool(
            name: "ping",
            meta: Metadata(fields: [MetaKey.logLevel: .string(LogLevel.warning.rawValue)]))

        // Reconnect resets logLevel to configuration default (nil) and invalidates cached base _meta.
        await client.disconnect()
        await server.stop()
        let (ct2, st2) = InMemoryTransport.makePair()
        let server2 = Server(
            info: .init(name: "meta-srv-2", version: "1.0"),
            capabilities: .init(logging: .init(), tools: .init()))
        await server2.setHandler(for: CallTool.self) { _, context in
            await recorder.record(
                logLevel: context.logLevel,
                custom: context.meta?["vendor.example/custom"]?.stringValue)
            return .init(content: [.text("ok")])
        }
        try await server2.start(transport: st2)
        defer { Task { await server2.stop() } }
        _ = try await client.connect(transport: ct2)
        _ = try await client.callTool(name: "ping")

        let seen = await recorder.seen
        try #require(seen.count == 7)
        #expect(seen[0].logLevel == nil && seen[0].custom == nil)
        #expect(seen[1].logLevel == nil && seen[1].custom == nil)
        #expect(seen[2].logLevel == .debug && seen[2].custom == nil)
        #expect(seen[3].logLevel == .error && seen[3].custom == "kept")
        #expect(seen[4].logLevel == .error && seen[4].custom == nil)
        #expect(seen[5].logLevel == .warning && seen[5].custom == nil)
        #expect(seen[6].logLevel == nil && seen[6].custom == nil)
    }
}
