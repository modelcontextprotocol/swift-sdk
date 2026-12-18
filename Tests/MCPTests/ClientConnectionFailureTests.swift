@preconcurrency import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Error bodies on non-2xx replies, and how `.automatic` tells a server that
// serves only the handshake from a failure.

/// A transport that records sent methods, answers nothing by itself, and
/// fails sends of selected methods with a given error.
private actor ScriptedTransport: Transport {
    nonisolated let logger = Logger(label: "scripted", factory: { _ in SwiftLogNoOpLogHandler() })
    private var failures: [String: Swift.Error] = [:]
    private(set) var sent: [[String: Value]] = []
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    init() {
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func fail(_ method: String, with error: Swift.Error) { failures[method] = error }

    func connect() async throws {}
    func disconnect() async { continuation.finish() }
    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let message = try JSONDecoder().decode(Value.self, from: data).objectValue ?? [:]
        sent.append(message)
        if let method = message["method"]?.stringValue, let error = failures[method] { throw error }
    }

    var methods: [String] { sent.compactMap { $0["method"]?.stringValue } }

    /// Waits until `count` messages were sent and returns the last one.
    func message(_ count: Int) async throws -> [String: Value] {
        let deadline = ContinuousClock.now + .seconds(30)
        while sent.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(sent.dropFirst(count - 1).first)
    }

    func reply(to message: [String: Value], _ body: String) throws {
        let id = try #require(message["id"])
        let idJSON = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
        continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(idJSON),\#(body)}"#.utf8))
    }
}

private let initializeResult =
    #""result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"old","version":"0"}}"#

@Suite("Automatic connection failures")
struct AutomaticConnectionFailureTests {
    private func client(timeout: Duration? = .seconds(10), mode: Client.ProtocolMode = .automatic) -> Client {
        Client(
            info: .init(name: "probe", version: "1.0"),
            configuration: .init(protocolMode: mode, discoveryTimeout: timeout))
    }

    @Test("A transport error on server/discover is rethrown without initialize")
    func rethrowsTransportErrors() async throws {
        let transport = ScriptedTransport()
        await transport.fail("server/discover", with: MCPError.transportError(HTTPStatusError(statusCode: 429)))
        let client = client()
        await #expect {
            _ = try await client.connect(transport: transport)
        } throws: { error in
            guard case .transportError(let underlying) = error as? MCPError else { return false }
            return (underlying as? HTTPStatusError)?.statusCode == 429
        }
        #expect(await transport.methods == ["server/discover"])
        await client.disconnect()
    }

    @Test("An authorization failure on server/discover is rethrown")
    func rethrowsAuthorizationFailures() async throws {
        let transport = ScriptedTransport()
        await transport.fail("server/discover", with: MCPError.transportError(HTTPStatusError(statusCode: 401)))
        let client = client()
        await #expect(throws: MCPError.self) { _ = try await client.connect(transport: transport) }
        #expect(await transport.methods == ["server/discover"])
        await client.disconnect()
    }

    @Test(
        "An HTTP 400, 404 or 405 refusal falls back to initialize",
        arguments: [400, 404, 405])
    func fallsBackOnRefusal(status: Int) async throws {
        let transport = ScriptedTransport()
        await transport.fail("server/discover", with: MCPError.transportError(HTTPStatusError(statusCode: status)))
        let client = client()
        let connecting = Task { try await client.connect(transport: transport) }
        let initialize = try await transport.message(2)
        #expect(initialize["method"] == "initialize")
        try await transport.reply(to: initialize, initializeResult)
        #expect(try await connecting.value.serverInfo?.name == "old")
        await client.disconnect()
    }

    @Test("An unanswered server/discover falls back to initialize after the timeout")
    func fallsBackOnTimeout() async throws {
        let transport = ScriptedTransport()
        let client = client(timeout: .milliseconds(50))
        let connecting = Task { try await client.connect(transport: transport) }
        #expect(try await transport.message(1)["method"] == "server/discover")
        let initialize = try await transport.message(2)
        #expect(initialize["method"] == "initialize")
        try await transport.reply(to: initialize, initializeResult)
        #expect(try await connecting.value.serverInfo?.name == "old")
        #expect(await client.connectionInfo?.isStateless == false)
        await client.disconnect()
    }

    @Test("A late answer to a timed-out server/discover is ignored")
    func ignoresLateAnswer() async throws {
        let transport = ScriptedTransport()
        let client = client(timeout: .milliseconds(50))
        let connecting = Task { try await client.connect(transport: transport) }
        let discover = try await transport.message(1)
        let initialize = try await transport.message(2)
        try await transport.reply(
            to: discover,
            #""result":{"supportedVersions":["2026-07-28"],"capabilities":{},"resultType":"complete"}"#)
        try await transport.reply(to: initialize, initializeResult)
        #expect(try await connecting.value.protocolVersion == Version.v2025_11_25)
        #expect(await client.connectionInfo?.isStateless == false)
        await client.disconnect()
    }

    @Test("A failing initialize after discovery is not sent again")
    func failingInitializeIsNotRepeated() async throws {
        let transport = ScriptedTransport()
        let client = client()
        let connecting = Task { try await client.connect(transport: transport) }
        // Ends a connect that would wait for a second initialize answer.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            await client.disconnect()
        }
        defer { watchdog.cancel() }

        let discover = try await transport.message(1)
        try await transport.reply(
            to: discover,
            #""result":{"supportedVersions":["2025-11-25"],"capabilities":{},"resultType":"complete"}"#)
        let initialize = try await transport.message(2)
        #expect(initialize["method"] == "initialize")
        try await transport.reply(to: initialize, #""error":{"code":-32000,"message":"Refused"}"#)

        await #expect {
            _ = try await connecting.value
        } throws: { error in
            (error as? MCPError)?.code == -32000
        }
        #expect(await transport.methods == ["server/discover", "initialize"])
        await client.disconnect()
    }

    @Test("An unsupported version in the fallback initialize result fails the connection")
    func fallbackRefusesUnsupportedVersion() async throws {
        let transport = ScriptedTransport()
        let client = client()
        let connecting = Task { try await client.connect(transport: transport) }
        // Ends a connect that would wait for a second initialize answer.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            await client.disconnect()
        }
        defer { watchdog.cancel() }

        let discover = try await transport.message(1)
        try await transport.reply(
            to: discover,
            #""error":{"code":-32022,"message":"Unsupported","data":{"supported":["2025-11-25"]}}"#)
        let initialize = try await transport.message(2)
        #expect(initialize["method"] == "initialize")
        try await transport.reply(
            to: initialize,
            #""result":{"protocolVersion":"1999-01-01","capabilities":{},"serverInfo":{"name":"old","version":"0"}}"#)

        await #expect(
            throws: MCPError.internalError("Server's protocol version is not supported: 1999-01-01")
        ) {
            _ = try await connecting.value
        }
        #expect(await transport.methods == ["server/discover", "initialize"])
        #expect(await client.connectionInfo == nil)
        await client.disconnect()
    }

    @Test("A pinned revision is not retried with another on -32022")
    func pinnedRevisionIsNotRetried() async throws {
        let transport = ScriptedTransport()
        let client = client(mode: .stateless(version: Version.v2026_07_28))
        let connecting = Task { try await client.connect(transport: transport) }
        let discover = try await transport.message(1)
        try await transport.reply(
            to: discover,
            #""error":{"code":-32022,"message":"Unsupported","data":{"supported":["2026-07-28"]}}"#)
        await #expect(throws: MCPError.self) { _ = try await connecting.value }
        #expect(await transport.methods == ["server/discover"])
        await client.disconnect()
    }

    @Test("A pinned revision the server does not list is not replaced")
    func pinnedRevisionIsNotReplaced() async throws {
        let transport = ScriptedTransport()
        let client = client(mode: .stateless(version: "2027-01-01"))
        let connecting = Task { try await client.connect(transport: transport) }
        let discover = try await transport.message(1)
        try await transport.reply(
            to: discover,
            #""result":{"supportedVersions":["2026-07-28"],"capabilities":{},"resultType":"complete"}"#)
        await #expect {
            _ = try await connecting.value
        } throws: { error in
            guard case .unsupportedProtocolVersion(let supported, let requested) = error as? MCPError else {
                return false
            }
            return supported == ["2026-07-28"] && requested == "2027-01-01"
        }
        #expect(await client.connectionInfo == nil)
        await client.disconnect()
    }
}

@Suite("Client configuration coding")
struct ClientConfigurationCodingTests {
    @Test("A configuration encoded before protocol modes still decodes")
    func decodesOldConfiguration() throws {
        let configuration = try JSONDecoder().decode(
            Client.Configuration.self, from: Data(#"{"strict":true}"#.utf8))
        #expect(configuration.isStrict)
        #expect(configuration.protocolMode == .automatic)
        #expect(configuration.logLevel == nil)
        #expect(configuration.discoveryTimeout == .seconds(10))
    }

    @Test("A configuration round-trips, including a nil discovery timeout")
    func roundTrips() throws {
        for configuration in [
            Client.Configuration(protocolMode: .automatic, logLevel: .info, discoveryTimeout: nil),
            Client.Configuration(
                isStrict: true, protocolMode: .stateless(version: "2026-07-28"), discoveryTimeout: .seconds(2)),
        ] {
            let data = try JSONEncoder().encode(configuration)
            #expect(try JSONDecoder().decode(Client.Configuration.self, from: data) == configuration)
        }
    }

    @Test("A saved client configuration writes durations in milliseconds")
    func savesMilliseconds() throws {
        #expect(
            try wireString(Client.Configuration())
                == #"{"discoveryTimeoutMs":10000,"maximumConcurrentServerRequests":4,"maximumContextInclusion":"none","multiRoundTrip":{"isEnabled":true,"maximumInputRequests":16,"maximumRounds":10},"protocolMode":{"automatic":{}},"strict":false}"#
        )
        let withTasks = try wireString(Client.Configuration(tasks: .init()))
        #expect(
            withTasks.contains(
                #""tasks":{"augmentation":"whenRequired","defaultPollIntervalMs":1000,"maximumPollIntervalMs":30000,"minimumPollIntervalMs":100}"#
            ))
        func saved(_ timeout: Duration?) throws -> String {
            try wireString(Client.Configuration(discoveryTimeout: timeout))
        }
        #expect(try saved(.seconds(Int64.max)).contains(#""discoveryTimeoutMs":\#(Int.max)"#))
        #expect(try saved(.seconds(-1)).contains(#""discoveryTimeoutMs":0"#))
    }

    @Test("discoveryTimeoutMs null means no timeout; absent means 10 seconds")
    func discoveryTimeoutKey() throws {
        func load(_ json: String) throws -> Duration? {
            try JSONDecoder().decode(Client.Configuration.self, from: Data(json.utf8)).discoveryTimeout
        }
        #expect(try load(#"{"strict":false,"discoveryTimeoutMs":null}"#) == nil)
        #expect(try load(#"{"strict":false}"#) == .seconds(10))
        #expect(try load(#"{"strict":false,"discoveryTimeoutMs":2500}"#) == .milliseconds(2500))
        #expect(try load(#"{"strict":false,"discoveryTimeoutMs":2500.9}"#) == .milliseconds(2500))
        #expect(try load(#"{"strict":false,"discoveryTimeoutMs":0}"#) == .zero)
        for invalid in ["-1", #""soon""#, "1e300", "{}"] {
            #expect(throws: DecodingError.self) {
                try load(#"{"strict":false,"discoveryTimeoutMs":\#(invalid)}"#)
            }
        }
        #expect(try wireString(Client.Configuration(discoveryTimeout: nil)).contains(#""discoveryTimeoutMs":null"#))
    }

    @Test("A configuration saved with the old duration form still decodes")
    func decodesOldDurationForm() throws {
        let old = String(decoding: try JSONEncoder().encode(Duration.seconds(2)), as: UTF8.self)
        func load(_ json: String) throws -> Duration? {
            try JSONDecoder().decode(Client.Configuration.self, from: Data(json.utf8)).discoveryTimeout
        }
        #expect(try load(#"{"strict":false,"discoveryTimeout":\#(old)}"#) == .seconds(2))
        #expect(try load(#"{"strict":false,"discoveryTimeout":null}"#) == nil)
        // The millisecond key wins over the old one, including explicit null.
        #expect(
            try load(#"{"strict":false,"discoveryTimeoutMs":500,"discoveryTimeout":\#(old)}"#) == .milliseconds(500))
        #expect(try load(#"{"strict":false,"discoveryTimeoutMs":null,"discoveryTimeout":\#(old)}"#) == nil)
        let alpha = Data(#"{"strict":false,"discoveryTimeout":\#(old)}"#.utf8)
        let resaved = try wireString(JSONDecoder().decode(Client.Configuration.self, from: alpha))
        #expect(resaved.contains(#""discoveryTimeoutMs":2000"#))
        #expect(!resaved.contains(#""discoveryTimeout":"#))
    }

    @Test("A sub-millisecond duration is saved rounded down")
    func roundsDown() throws {
        let saved = try wireString(Client.Configuration(discoveryTimeout: .microseconds(2999)))
        #expect(saved.contains(#""discoveryTimeoutMs":2,"#))
        #expect(
            try JSONDecoder().decode(Client.Configuration.self, from: Data(saved.utf8)).discoveryTimeout
                == .milliseconds(2))
        // A positive duration is never saved as zero.
        let short = try wireString(Client.Configuration(discoveryTimeout: .nanoseconds(1)))
        #expect(short.contains(#""discoveryTimeoutMs":1,"#))
    }
}

@Suite("Outgoing message fields")
struct OutgoingMessageTests {
    @Test("A request's fields are read in one pass")
    func readsRequest() {
        let message = OutgoingMessage(
            Data(
                #"{"jsonrpc":"2.0","id":7,"method":" tools/call ","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                    .utf8))
        #expect(message.requestID == .number(7))
        #expect(message.method == " tools/call ")
        #expect(message.operationKey == "tools/call")
        #expect(message.protocolVersion == "2026-07-28")
        #expect(message.cancelledRequestID == nil)
    }

    @Test("Responses, notifications and cancellations are not requests")
    func readsOthers() {
        let response = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":"a","result":{}}"#.utf8))
        #expect(response.requestID == nil)
        #expect(response.responseID == .string("a"))
        #expect(response.method == nil)
        let cancelled = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r1"}}"#.utf8))
        #expect(cancelled.requestID == nil)
        #expect(cancelled.cancelledRequestID == .string("r1"))
        let read = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"file:///a","name":"x"}}"#.utf8))
        #expect(read.nameValue == "file:///a")
        #expect(read.operationKey == "resources/read")
        let call = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo"}}"#.utf8))
        #expect(call.nameValue == "echo")
        #expect(call.operationKey == "tools/call echo")
        let blankTool = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"   "}}"#.utf8))
        #expect(blankTool.operationKey == "tools/call")
        let batch = OutgoingMessage(Data(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#.utf8))
        #expect(batch.requestID == nil)
    }

    @Test("Fast-path scanner and JSONSerialization fallback agree across message shapes")
    func scannerMatchesJSONSerializationFallback() {
        func reference(_ data: Data) -> (
            requestID: ID?, responseID: ID?, method: String?, nameValue: String?, protocolVersion: String?,
            cancelledRequestID: ID?
        ) {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let method = json?["method"] as? String
            let params = json?["params"] as? [String: Any]
            let nameValue = method.flatMap {
                MCPRequestHeaders.nameValue(
                    method: $0, name: params?["name"] as? String, uri: params?["uri"] as? String,
                    taskID: params?["taskId"] as? String)
            }
            let requestID = json.flatMap { json in
                json["method"] is String ? JSONRPCMessageKind.extractID(from: json) : nil
            }
            let responseID = json.flatMap { json -> ID? in
                guard json["method"] == nil, json["result"] != nil || json["error"] != nil else { return nil }
                return JSONRPCMessageKind.extractID(from: json)
            }
            let protocolVersion = (params?["_meta"] as? [String: Any])?[MetaKey.protocolVersion] as? String
            let cancelledRequestID =
                method == CancelledNotification.name && json?["id"] == nil
                ? JSONRPCMessageKind.extractID(from: ["id": params?["requestId"] as Any]) : nil
            return (requestID, responseID, method, nameValue, protocolVersion, cancelledRequestID)
        }

        let largePayload = String(repeating: "QUJDREVGR0hJSktMTU5PUA==", count: 8192)
        let cases: [String] = [
            // Large tools/call payload (exercises fast-path string skipping)
            #"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"upload","arguments":{"blob":"\#(largePayload)"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#,
            #"{"jsonrpc":"2.0","id":"req-1","method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#,
            // resources/read, tasks/get, prompts/get
            #"{"jsonrpc":"2.0","id":10,"method":"resources/read","params":{"uri":"file:///tmp/a.txt","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#,
            #"{"jsonrpc":"2.0","id":"t1","method":"tasks/get","params":{"taskId":"task-99"}}"#,
            #"{"jsonrpc":"2.0","id":11,"method":"prompts/get","params":{"name":"summarize"}}"#,
            // Empty protocolVersion (unescaped fast path and escaped-key fallback)
            #"{"jsonrpc":"2.0","id":12,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":""}}}"#,
            #"{"jsonrpc":"2.0","id":13,"method":"tools/list","params":{"\u005fmeta":{"io.modelcontextprotocol/protocolVersion":""}}}"#,
            // notifications/cancelled variants (fallback path)
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r-9"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":true}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"notifications/cancelled","params":{"requestId":7}}"#,
            // Non-request shapes: batch, responses (result/error/edge cases), non-object, malformed
            #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","id":"resp-1","result":null}"#,
            #"{"jsonrpc":"2.0","id":42,"error":{"code":-32601,"message":"not found"}}"#,
            #"{"jsonrpc":"2.0","id":"err-1","error":{"code":-32600,"message":"bad"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","id":7,"method":null,"result":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","id":8,"method":123,"result":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"ping","result":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","\u0069d":"resp-esc","result":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","id":10,"\u0072esult":{"ok":true}}"#,
            #"{"jsonrpc":"2.0","id":true,"result":{}}"#,
            #"{"jsonrpc":"2.0","id":1.5,"result":{}}"#,
            #"{"jsonrpc":"2.0","id":1.0,"result":{}}"#,
            #"null"#,
            #"not-json"#,
            // Escaped keys and duplicate keys (force fallback)
            #"{"jsonrpc":"2.0","\u0069d":99,"\u006dethod":"tools/call","params":{"\u006eame":"escaped"}}"#,
            #"{"jsonrpc":"2.0","id":1,"id":2,"method":"tools/call","params":{"name":"dup"}}"#,
            // Non-standard IDs (null, boolean, float, scientific notation)
            #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1.0,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1e2,"method":"ping"}"#,
        ]

        for json in cases {
            let data = Data(json.utf8)
            let sliced = Data([0xFF, 0xFF] + data)[2...]
            #expect(sliced.startIndex == 2)
            let expected = reference(data)
            for input in [data, sliced] {
                let actual = OutgoingMessage(input)
                #expect(actual.requestID == expected.requestID, "requestID mismatch for \(json.prefix(80))")
                #expect(actual.responseID == expected.responseID, "responseID mismatch for \(json.prefix(80))")
                #expect(actual.method == expected.method, "method mismatch for \(json.prefix(80))")
                #expect(actual.nameValue == expected.nameValue, "nameValue mismatch for \(json.prefix(80))")
                #expect(actual.protocolVersion == expected.protocolVersion, "protocolVersion mismatch for \(json.prefix(80))")
                #expect(actual.cancelledRequestID == expected.cancelledRequestID, "cancelledRequestID mismatch for \(json.prefix(80))")
            }
        }
    }
}

#if swift(>=6.1)
    @Suite("HTTP error bodies")
    struct HTTPErrorBodyTests {
        let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
        let request = Data(#"{"jsonrpc":"2.0","id":"r1","method":"tools/call","params":{"name":"x"}}"#.utf8)

        func makeTransport(
            _ handler: @escaping @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)
        ) async -> HTTPClientTransport {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            await IsolatedMockURLProtocol.setHandler(key: key, handler)
            return HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
        }

        func reply(_ status: Int, _ body: String, session: String? = nil) -> (HTTPURLResponse, Data) {
            var headers = ["Content-Type": "application/json"]
            headers["Mcp-Session-Id"] = session
            return (
                HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                Data(body.utf8)
            )
        }

        @Test("An error with another request's ID fails the request with the status")
        func foreignIDFails() async throws {
            let transport = await makeTransport { _ in
                reply(400, #"{"jsonrpc":"2.0","id":"server-error","error":{"code":-32600,"message":"Bad"}}"#)
            }
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return (underlying as? HTTPStatusError)?.statusCode == 400
            }
            await transport.disconnect()
        }

        @Test("An error with the id \"1\" does not answer request 1: it fails with the status")
        func stringIDDoesNotAnswerNumberID() async throws {
            let transport = await makeTransport { _ in
                reply(400, #"{"jsonrpc":"2.0","id":"1","error":{"code":-32602,"message":"Bad params"}}"#)
            }
            try await transport.connect()
            await #expect {
                try await transport.send(
                    Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x"}}"#.utf8))
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return (underlying as? HTTPStatusError)?.statusCode == 400
            }
            await transport.disconnect()
        }

        @Test("A result on a non-2xx reply is not delivered")
        func resultOnErrorStatusFails() async throws {
            let transport = await makeTransport { _ in
                reply(500, #"{"jsonrpc":"2.0","id":"r1","result":{"content":[]}}"#)
            }
            try await transport.connect()
            await #expect(throws: MCPError.self) { try await transport.send(request) }
            await transport.disconnect()
        }

        @Test("An error for the request is delivered")
        func matchingErrorIsDelivered() async throws {
            let body = #"{"jsonrpc":"2.0","id":"r1","error":{"code":-32602,"message":"Bad params"}}"#
            let transport = await makeTransport { _ in reply(400, body) }
            try await transport.connect()
            try await transport.send(request)
            var iterator = await transport.receive().makeAsyncIterator()
            #expect(try await iterator.next() == Data(body.utf8))
            await transport.disconnect()
        }

        @Test(
            "An error for the request on a 408, 429 or 5xx fails with the status",
            arguments: [408, 429, 500, 503])
        func unavailableStatusFails(status: Int) async throws {
            let transport = await makeTransport { _ in
                reply(status, #"{"jsonrpc":"2.0","id":"r1","error":{"code":-32000,"message":"Connection closed"}}"#)
            }
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return (underlying as? HTTPStatusError)?.statusCode == status
            }
            await transport.disconnect()
        }

        @Test("A 503 with a JSON-RPC error on server/discover is rethrown without initialize")
        func unavailableDiscoverIsRethrown() async throws {
            actor Methods {
                private(set) var sent: [String] = []
                func append(_ method: String) { sent.append(method) }
            }
            let methods = Methods()
            let transport = await makeTransport { request in
                let message = (try? JSONSerialization.jsonObject(with: Self.body(of: request))) as? [String: Any] ?? [:]
                await methods.append(message["method"] as? String ?? "")
                let id = message["id"] as? String ?? ""
                return reply(
                    503, #"{"jsonrpc":"2.0","id":"\#(id)","error":{"code":-32000,"message":"Connection closed"}}"#)
            }
            let client = Client(
                info: .init(name: "probe", version: "1.0"),
                configuration: .init(protocolMode: .automatic, discoveryTimeout: nil))

            await #expect {
                try await client.connect(transport: transport)
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return (underlying as? HTTPStatusError)?.statusCode == 503
            }
            #expect(await methods.sent == [DiscoverServer.name])
            await client.disconnect()
        }

        static func body(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return data
        }

        @Test("A notification's non-2xx reply fails with the status")
        func notificationErrorFails() async throws {
            let transport = await makeTransport { _ in
                reply(400, #"{"jsonrpc":"2.0","id":"r1","error":{"code":-32600,"message":"Bad"}}"#)
            }
            try await transport.connect()
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            await transport.disconnect()
        }

        @Test("A 404 clears the session ID with or without an error body for the request")
        func notFoundClearsSession() async throws {
            for body in [
                #"{"jsonrpc":"2.0","id":"r1","error":{"code":-32001,"message":"Session not found"}}"#,
                #"{"jsonrpc":"2.0","id":"server-error","error":{"code":-32001,"message":"Session not found"}}"#,
            ] {
                let transport = await makeTransport { request in
                    if request.value(forHTTPHeaderField: "Mcp-Session-Id") == nil {
                        return reply(200, #"{"jsonrpc":"2.0","id":"r0","result":{}}"#, session: "s1")
                    }
                    return reply(404, body)
                }
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"r0","method":"ping"}"#.utf8))
                #expect(await transport.sessionID == "s1")
                try? await transport.send(request)
                #expect(await transport.sessionID == nil)
                await transport.disconnect()
            }
        }
    }
#endif

#if swift(>=6.1)
    /// Never answers `server/discover`, answers `initialize`, and records
    /// when the `server/discover` request is stopped.
    private final class UnansweredDiscoverProtocol: URLProtocol {
        actor State {
            private(set) var discoverStopped = false
            func stopped() { discoverStopped = true }
        }
        static let state = State()

        private var isDiscover = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let message = (try? JSONSerialization.jsonObject(with: body())) as? [String: Any] ?? [:]
            let method = message["method"] as? String
            isDiscover = method == DiscoverServer.name
            guard !isDiscover else { return }
            var status = 202
            var data = Data()
            if method == Initialize.name, let id = message["id"] as? String {
                status = 200
                data = Data(
                    #"{"jsonrpc":"2.0","id":"\#(id)","result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"old","version":"0"}}}"#
                        .utf8)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {
            guard isDiscover else { return }
            let state = Self.state
            Task { await state.stopped() }
        }

        private func body() -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    @Suite("Discovery timeout over HTTP", .timeLimit(.minutes(2)))
    struct DiscoveryTimeoutHTTPTests {
        @Test("A timed-out server/discover closes its POST")
        func closesTimedOutDiscover() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [UnansweredDiscoverProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: URL(string: "http://127.0.0.1:9/mcp")!, configuration: configuration,
                opensStandaloneStream: false)
            let client = Client(
                info: .init(name: "probe", version: "1.0"),
                configuration: .init(protocolMode: .automatic, discoveryTimeout: .milliseconds(100)))

            let result = try await client.connect(transport: transport)
            #expect(result.protocolVersion == Version.v2025_11_25)
            // A loaded machine (a simulator in CI) can take over a second.
            let deadline = ContinuousClock.now + .seconds(10)
            while await !UnansweredDiscoverProtocol.state.discoverStopped, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await UnansweredDiscoverProtocol.state.discoverStopped)
            await client.disconnect()
        }

        /// The discovery timeouts of the tests below, shortest first. Each test
        /// needs the sign-in of `server/discover` to start before the timeout
        /// runs out, and a loaded runner can delay the request by seconds: an
        /// attempt where the sign-in started later does not test the timer, so
        /// it is run again with the next timeout.
        static let discoveryTimeouts: [Duration] = [.seconds(1), .seconds(4), .seconds(12)]

        // A user who takes longer than `discoveryTimeout` to sign in must not
        // be asked to sign in again, nor be moved to the handshake.
        @Test("Signing in does not count against the discovery timeout")
        func signInOutlastsDiscoveryTimeout() async throws {
            for timeout in Self.discoveryTimeouts {
                let attempt = SignInAttempt(timeout: timeout)
                let connecting = Task { try await attempt.connect() }
                guard try await attempt.timerWaitsForSignIn() else {
                    await attempt.abandon(connecting)
                    continue
                }
                attempt.authorizer.release()
                guard case .returned(let result) = await attempt.outcome(of: connecting) else {
                    Issue.record("connect did not return a result")
                    await attempt.client.disconnect()
                    return
                }
                #expect(result.protocolVersion == Version.v2026_07_28)
                #expect(attempt.authorizer.challenges == 1)
                #expect(ChallengedDiscoverProtocol.state.methods(of: attempt.host) == [DiscoverServer.name])
                await attempt.client.disconnect()
                return
            }
            Issue.record("The sign-in of server/discover started after every discovery timeout")
        }

        // Reading a token can need the user too, such as a Keychain item
        // behind Face ID: that time is authorization time as well.
        @Test("Authorizer time in authorizationHeaders does not count against the discovery timeout")
        func headersOutlastDiscoveryTimeout() async throws {
            for timeout in Self.discoveryTimeouts {
                let attempt = SignInAttempt(timeout: timeout, stage: .headers)
                let connecting = Task { try await attempt.connect() }
                guard try await attempt.timerWaitsForSignIn() else {
                    await attempt.abandon(connecting)
                    continue
                }
                attempt.authorizer.release()
                guard case .returned(let result) = await attempt.outcome(of: connecting) else {
                    Issue.record("connect did not return a result")
                    await attempt.client.disconnect()
                    return
                }
                #expect(result.protocolVersion == Version.v2026_07_28)
                #expect(attempt.authorizer.challenges == 0)
                #expect(ChallengedDiscoverProtocol.state.methods(of: attempt.host) == [DiscoverServer.name])
                await attempt.client.disconnect()
                return
            }
            Issue.record("The header building of server/discover started after every discovery timeout")
        }

        // So can a requestModifier that reads a credential of its own.
        @Test("requestModifier time does not count against the discovery timeout")
        func modifierOutlastsDiscoveryTimeout() async throws {
            for timeout in Self.discoveryTimeouts {
                let attempt = SignInAttempt(timeout: timeout, stage: .modifier)
                let connecting = Task { try await attempt.connect() }
                guard try await attempt.timerWaitsForSignIn() else {
                    await attempt.abandon(connecting)
                    continue
                }
                attempt.authorizer.release()
                guard case .returned(let result) = await attempt.outcome(of: connecting) else {
                    Issue.record("connect did not return a result")
                    await attempt.client.disconnect()
                    return
                }
                #expect(result.protocolVersion == Version.v2026_07_28)
                #expect(attempt.authorizer.challenges == 0)
                #expect(ChallengedDiscoverProtocol.state.methods(of: attempt.host) == [DiscoverServer.name])
                await attempt.client.disconnect()
                return
            }
            Issue.record("The requestModifier of server/discover started after every discovery timeout")
        }

        @Test("The discovery timeout starts again after signing in")
        func timeoutAfterSignIn() async throws {
            for timeout in Self.discoveryTimeouts {
                // The server never answers the authorized server/discover.
                let attempt = SignInAttempt(timeout: timeout, host: "silent.test")
                let connecting = Task { try await attempt.connect() }
                guard try await attempt.timerWaitsForSignIn() else {
                    await attempt.abandon(connecting)
                    continue
                }
                attempt.authorizer.release()
                guard case .returned(let result) = await attempt.outcome(of: connecting) else {
                    Issue.record("connect did not return a result")
                    await attempt.client.disconnect()
                    return
                }
                #expect(result.protocolVersion == Version.v2025_11_25)
                #expect(attempt.authorizer.challenges == 1)
                await attempt.client.disconnect()
                return
            }
            Issue.record("The sign-in of server/discover started after every discovery timeout")
        }

        @Test("A sign-in that fails after the deadline fails connect without falling back to initialize")
        func failedSignInAfterDeadlineThrows() async throws {
            for timeout in Self.discoveryTimeouts {
                let attempt = SignInAttempt(timeout: timeout, succeeds: false)
                let connecting = Task { try await attempt.connect() }
                guard try await attempt.timerWaitsForSignIn() else {
                    await attempt.abandon(connecting)
                    continue
                }
                attempt.authorizer.release()
                let outcome = await attempt.outcome(of: connecting)
                #expect(outcome.error != nil, "\(outcome)")
                #expect(attempt.authorizer.challenges == 1)
                #expect(ChallengedDiscoverProtocol.state.methods(of: attempt.host).isEmpty)
                await attempt.client.disconnect()
                return
            }
            Issue.record("The sign-in of server/discover started after every discovery timeout")
        }

        // The sign-in ignores cancellation, so only the discovery timer's
        // cancellation handler can end its wait.
        @Test("Cancelling connect during sign-in stops waiting promptly")
        func cancellingConnectDuringSignIn() async throws {
            for timeout in Self.discoveryTimeouts {
                let attempt = SignInAttempt(timeout: timeout)
                let connecting = Task { try await attempt.connect() }
                guard try await attempt.timerWaitsForSignIn() else {
                    await attempt.abandon(connecting)
                    continue
                }
                connecting.cancel()

                let finished = await withTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        _ = try? await connecting.value
                        return true
                    }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(5))
                        return false
                    }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
                #expect(finished)
                let deadline = ContinuousClock.now + .seconds(5)
                while await attempt.transport.authorizationWaiterCount > 0, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(await attempt.transport.authorizationWaiterCount == 0)
                #expect(attempt.authorizer.signInsEnded == 0)
                attempt.authorizer.release()
                await attempt.client.disconnect()
                return
            }
            Issue.record("The sign-in of server/discover started after every discovery timeout")
        }
    }

    /// One attempt of a discovery timeout test: a client in automatic mode,
    /// with `timeout` as its discovery timeout, connecting to `host` through
    /// a sign-in that lasts until ``SlowSignInAuthorizer/release()``.
    private struct SignInAttempt: Sendable {
        let host: String
        let authorizer: SlowSignInAuthorizer
        let transport: HTTPClientTransport
        let client: Client
        let timeout: Duration
        /// Before `connect`, so before the discovery timer starts.
        let start = ContinuousClock.now

        init(
            timeout: Duration, host suffix: String = "answering.test", succeeds: Bool = true,
            stage: SlowSignInAuthorizer.Stage = .challenge
        ) {
            host = "\(UUID().uuidString).\(suffix)"
            let authorizer = SlowSignInAuthorizer(succeeds: succeeds, stage: stage)
            self.authorizer = authorizer
            let signIn: @Sendable (inout URLRequest) async throws -> Void = { _ in
                if stage == .modifier { try await authorizer.signIn() }
            }
            transport = ChallengedDiscoverProtocol.transport(
                host: host, authorizer: authorizer, requestModifier: signIn)
            client = Client(
                info: .init(name: "probe", version: "1.0"),
                configuration: .init(protocolMode: .automatic, discoveryTimeout: timeout))
            self.timeout = timeout
        }

        func connect() async throws -> Client.ConnectionInfo {
            try await client.connect(transport: transport)
        }

        /// Waits until the discovery timer has passed its deadline and waits
        /// for the sign-in of `server/discover`. `false` when the sign-in
        /// started after that deadline: the probe then timed out first and
        /// `connect` moved on to `initialize`, so the attempt does not test
        /// the timer. A sign-in that starts before the deadline is that of
        /// `server/discover`, because `initialize` is sent only after it.
        func timerWaitsForSignIn() async throws -> Bool {
            let deadline = start + timeout
            while authorizer.firstSignInStart == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let started = authorizer.firstSignInStart, started < deadline else { return false }
            let limit = deadline + .seconds(10)
            while await transport.authorizationWaiterCount == 0, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await transport.authorizationWaiterCount == 1)
            return true
        }

        /// The outcome of `connecting`. One still running after 30 seconds is
        /// recorded as an issue, with the attempt's state, and cancelled, so a
        /// stuck `connect` does not stall the suite.
        func outcome<T: Sendable>(
            of connecting: Task<T, any Swift.Error>, sourceLocation: SourceLocation = #_sourceLocation
        ) async -> Outcome<T> {
            let result = await MCPTests.outcome(within: .seconds(30)) { try await connecting.value }
            if result.didTimeOut {
                Issue.record(
                    """
                    connect did not return: discovery timeout \(timeout), \(authorizer.challenges) sign-ins, \
                    \(authorizer.signInsEnded) ended, \(await transport.authorizationWaiterCount) waiting, \
                    authorized \(ChallengedDiscoverProtocol.state.methods(of: host))
                    """, sourceLocation: sourceLocation)
                connecting.cancel()
                authorizer.release()
            }
            return result
        }

        /// Ends an attempt that did not test the timer.
        func abandon<T: Sendable>(_ connecting: Task<T, any Swift.Error>) async {
            authorizer.release()
            _ = await outcome(of: connecting)
            await client.disconnect()
        }
    }

    /// Signs in on a 401 like a user at a browser, then authorizes every
    /// request when `succeeds` is `true`. The sign-in ignores cancellation
    /// and lasts until ``release()``. With the `.headers` stage the sign-in
    /// is instead the first `authorizationHeaders(for:method:)` call, like
    /// reading a Keychain item behind Face ID, and no request is challenged.
    /// With the `.modifier` stage, the transport's `requestModifier` signs in.
    private final class SlowSignInAuthorizer: HTTPClientAuthorizer {
        enum Stage { case challenge, headers, modifier }

        private struct SignInDenied: LocalizedError {
            var errorDescription: String? { "User cancelled sign-in" }
        }

        private struct State {
            var signedIn = false
            var challengeCount = 0
            var firstChallenge: ContinuousClock.Instant?
            var endedCount = 0
            var released = false
            /// Every sign-in waiting for ``release()``. Cancelling `connect` can
            /// send `notifications/cancelled`, which is challenged too, so more
            /// than one can wait.
            var pendingReleases: [CheckedContinuation<Void, Never>] = []
        }

        private let state = Mutex(State())
        private let succeeds: Bool
        private let stage: Stage

        init(succeeds: Bool = true, stage: Stage = .challenge) {
            self.succeeds = succeeds
            self.stage = stage
        }

        var challenges: Int { state.withLock { $0.challengeCount } }
        /// When the first sign-in started, if one has.
        var firstSignInStart: ContinuousClock.Instant? { state.withLock { $0.firstChallenge } }
        /// Sign-ins that returned or threw.
        var signInsEnded: Int { state.withLock { $0.endedCount } }
        var maximumAuthorizationAttempts: Int { 2 }

        /// Ends every sign-in, and lets later ones end at once.
        func release() {
            let pending = state.withLock { state in
                state.released = true
                defer { state.pendingReleases = [] }
                return state.pendingReleases
            }
            for continuation in pending { continuation.resume() }
        }

        func prepare(for endpoint: URL, session: URLSession) async throws {}

        func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
            if stage == .headers {
                try await signIn()
            }
            return state.withLock { $0.signedIn ? ["Authorization": "Bearer signed-in"] : [:] }
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            state.withLock { $0.challengeCount += 1 }
            try await signIn()
            return .retry
        }

        /// Waits for ``release()``, then signs in, or throws when `succeeds` is `false`.
        func signIn() async throws {
            state.withLock { state in
                if state.firstChallenge == nil { state.firstChallenge = ContinuousClock.now }
            }
            defer { state.withLock { $0.endedCount += 1 } }
            // The continuation is resumed after the lock is released.
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    if !state.released { state.pendingReleases.append(continuation) }
                    return state.released
                }
                if now { continuation.resume() }
            }
            guard succeeds else { throw SignInDenied() }
            state.withLock { $0.signedIn = true }
        }
    }

    /// Answers 401 to a request without credentials. With them, hosts ending
    /// in `.silent.test` never answer `server/discover`; others serve
    /// 2026-07-28, and all answer `initialize`.
    private final class ChallengedDiscoverProtocol: URLProtocol {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var authorized: [String: [String]] = [:]
            func record(_ method: String, host: String) { lock.withLock { authorized[host, default: []].append(method) } }
            /// The methods of authorized requests to `host`.
            func methods(of host: String) -> [String] { lock.withLock { authorized[host] ?? [] } }
        }
        static let state = State()

        static func transport(
            host: String, authorizer: any HTTPClientAuthorizer,
            requestModifier: @escaping @Sendable (inout URLRequest) async throws -> Void = { _ in }
        ) -> HTTPClientTransport {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ChallengedDiscoverProtocol.self]
            return HTTPClientTransport(
                endpoint: URL(string: "https://\(host)/mcp")!, configuration: configuration, opensStandaloneStream: false,
                authorizer: authorizer, requestModifier: requestModifier)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let host = request.url?.host ?? ""
            guard request.value(forHTTPHeaderField: "Authorization") != nil else {
                return reply(401, headers: ["WWW-Authenticate": "Bearer"])
            }
            let message = (try? JSONSerialization.jsonObject(with: body())) as? [String: Any] ?? [:]
            let method = message["method"] as? String ?? ""
            let id = message["id"] as? String ?? ""
            Self.state.record(method, host: host)
            switch method {
            case DiscoverServer.name where host.hasSuffix(".silent.test"):
                return
            case DiscoverServer.name:
                reply(
                    200,
                    #"{"jsonrpc":"2.0","id":"\#(id)","result":{"supportedVersions":["2026-07-28"],"capabilities":{},"resultType":"complete"}}"#
                )
            case Initialize.name:
                reply(
                    200,
                    #"{"jsonrpc":"2.0","id":"\#(id)","result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"old","version":"0"}}}"#
                )
            default:
                reply(202)
            }
        }

        override func stopLoading() {}

        private func reply(_ status: Int, _ body: String = "", headers: [String: String] = [:]) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        private func body() -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }
#endif
