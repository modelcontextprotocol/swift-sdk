import Foundation
import Testing

@testable import MCP

@Suite("Performance Optimizations")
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
}
