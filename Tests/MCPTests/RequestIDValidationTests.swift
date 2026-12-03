import Foundation
import Testing

@testable import MCP

// A request's id must be a string or an integer and not null; `""` is a
// valid id. A message with a `method` and an invalid `id` or `jsonrpc` is
// an invalid request, answered with -32600, never a notification
// (JSON-RPC 2.0 §5; basic/index.mdx "Requests"). A message with a `method`
// and an `id` that also has a `result` or an `error` is a response when it
// reads as one, the `method` ignored, and otherwise an invalid request whose
// -32600 carries the `id`.

/// Ids a request may have, as JSON, with the id the answer echoes.
private let validIDs: [(json: String, echo: Value)] = [
    (#""""#, ""), (#""x""#, "x"), ("0", 0), ("-1", -1),
] + largeIntegerIDs

/// An id above 2^53, which only a 64-bit `Int` holds (watchOS's arm64_32
/// has a 32-bit `Int`).
#if _pointerBitWidth(_64)
private let largeIntegerIDs: [(json: String, echo: Value)] = [
    ("9007199254740993", .int(9_007_199_254_740_993))
]
#else
private let largeIntegerIDs: [(json: String, echo: Value)] = []
#endif

/// Ids a request may not have, as JSON.
private let invalidIDs = ["1.5", "5.2", "null", "[]", "{}", "true", "1e20"]

/// Requests with a valid id and an invalid `jsonrpc`, as JSON.
private let invalidVersions = [
    #"{"id":1,"method":"tools/list"}"#,
    #"{"jsonrpc":"1.0","id":1,"method":"tools/list"}"#,
    #"{"jsonrpc":null,"id":1,"method":"tools/list"}"#,
]

private func makeServer() async -> Server {
    let server = Server(name: "ids", version: "1.0", capabilities: .init(tools: .init()))
    await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }
    return server
}

private func decode(_ data: Data?) throws -> Value {
    try JSONDecoder().decode(Value.self, from: try #require(data))
}

@Suite("Request ids on a message stream", .timeLimit(.minutes(2)))
struct StreamRequestIDTests {
    private actor Inbox {
        private(set) var values: [Value] = []
        func add(_ value: Value) { values.append(value) }
    }

    /// Sends one raw line to a started server, then a ping, and returns the
    /// messages it sends back other than the ping's answer, once that
    /// answer and `expected` others are in. An answer the receive loop
    /// sends itself precedes the ping's.
    private func replies(to line: String, expected: Int = 1) async throws -> [Value] {
        let server = await makeServer()
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        try await clientEnd.connect()
        let stream = await clientEnd.receive()
        let inbox = Inbox()
        let collector = Task {
            for try await data in stream { await inbox.add(try JSONDecoder().decode(Value.self, from: data)) }
        }
        try await clientEnd.send(Data(line.utf8))
        try await clientEnd.send(Data(#"{"jsonrpc":"2.0","id":"sentinel","method":"ping"}"#.utf8))
        let isSentinel: (Value) -> Bool = { $0.objectValue?["id"] == "sentinel" }
        let deadline = ContinuousClock.now + .seconds(30)
        var values: [Value] = []
        repeat {
            try await Task.sleep(for: .milliseconds(10))
            values = await inbox.values
        } while ContinuousClock.now < deadline
            && !(values.contains(where: isSentinel) && values.count(where: { !isSentinel($0) }) >= expected)
        collector.cancel()
        await clientEnd.disconnect()
        await server.stop()
        return values.filter { !isSentinel($0) }
    }

    @Test("A valid id is echoed", arguments: validIDs.indices)
    func validID(_ index: Int) async throws {
        let (json, echo) = validIDs[index]
        let replies = try await replies(to: #"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list"}"#)
        #expect(replies.count == 1)
        #expect(replies.first?.objectValue?["id"] == echo)
        #expect(replies.first?.objectValue?["result"] != nil)
    }

    @Test("An invalid id gets one -32600 with a null id", arguments: invalidIDs + ["1e400"])
    func invalidID(_ json: String) async throws {
        let replies = try await replies(to: #"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list"}"#)
        #expect(replies.count == 1)
        #expect(replies.first?.objectValue?["id"] == .null)
        #expect(replies.first?.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("An invalid jsonrpc gets one -32600 with the request's id", arguments: invalidVersions)
    func invalidVersion(_ line: String) async throws {
        let replies = try await replies(to: line)
        #expect(replies.count == 1)
        #expect(replies.first?.objectValue?["id"] == 1)
        #expect(replies.first?.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("A request with a null id does not decode")
    func nullIDRequest() {
        let data = Data(#"{"jsonrpc":"2.0","id":null,"method":"tools/list"}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Request<ListTools>.self, from: data) }
    }

    @Test("A message with an id does not decode as a notification")
    func notificationWithID() {
        let data = Data(#"{"jsonrpc":"2.0","id":1.5,"method":"notifications/initialized"}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Message<InitializedNotification>.self, from: data)
        }
    }

    @Test("A batch with invalid items answers valid requests alongside per-item -32600")
    func batchInvalidItemsKeepValidReplies() async throws {
        let batch =
            #"[{"jsonrpc":"2.0","id":null,"method":"tools/list"},{"jsonrpc":"1.0","id":7,"method":"tools/list"},1,{"jsonrpc":"2.0","id":2,"method":"tools/list"}]"#
        let replies = try await replies(to: batch)
        let items = try #require(replies.first?.arrayValue)
        #expect(items.count == 4)
        #expect(items[0].objectValue?["id"] == .null)
        #expect(items[0].objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(items[1].objectValue?["id"] == 7)
        #expect(items[1].objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(items[2].objectValue?["id"] == .null)
        #expect(items[2].objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(items[3].objectValue?["id"] == 2)
        #expect(items[3].objectValue?["result"] != nil)
    }

    @Test("A batch answers requests only: no reply to a notification or a response")
    func batchNotificationsResponsesAndShapes() async throws {
        let batch =
            #"[{"jsonrpc":"2.0","method":"notifications/vendor"},{"jsonrpc":"2.0","id":7},{"jsonrpc":"2.0","id":8,"method":""},{"jsonrpc":"2.0","id":5,"result":{}},{"jsonrpc":"2.0","id":6,"error":{"code":-32603,"message":"x"}},{"jsonrpc":"2.0","id":2,"method":"tools/list"}]"#
        let replies = try await replies(to: batch)
        #expect(replies.count == 1)
        let items = try #require(replies.first?.arrayValue)
        // The notification and the two responses get nothing; an item with
        // an id but no method is an invalid request; an empty method is a
        // method that does not exist.
        #expect(items.count == 3)
        #expect(items[0].objectValue?["id"] == 7)
        #expect(items[0].objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(items[1].objectValue?["id"] == 8)
        #expect(items[1].objectValue?["error"]?.objectValue?["code"] == -32601)
        #expect(items[2].objectValue?["id"] == 2)
        #expect(items[2].objectValue?["result"] != nil)
    }

    @Test("A batch item with a method and a result or an error is a response when it reads as one, else -32600")
    func batchRequestWithAnswerMember() async throws {
        let batch =
            #"[{"jsonrpc":"2.0","id":3,"method":"tools/list","result":{}},{"jsonrpc":"2.0","id":4,"method":"tools/list","error":{"code":-32603,"message":"x"}},{"jsonrpc":"2.0","id":5,"method":"tools/list","error":5},{"jsonrpc":"2.0","id":2,"method":"tools/list"}]"#
        let replies = try await replies(to: batch)
        let items = try #require(replies.first?.arrayValue)
        // The first two are responses, which get nothing.
        #expect(items.count == 2)
        #expect(items[0].objectValue?["id"] == 5)
        #expect(items[0].objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(
            items[0].objectValue?["error"]?.objectValue?["message"]
                == "Invalid Request: result and error must not appear in a request")
        #expect(items[1].objectValue?["id"] == 2)
        #expect(items[1].objectValue?["result"] != nil)
    }

    @Test("A batch of responses gets no reply")
    func batchOfResponses() async throws {
        let batch =
            #"[{"jsonrpc":"2.0","id":5,"result":{}},{"jsonrpc":"2.0","id":"x","result":{}},"#
            + #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}]"#
        #expect(try await replies(to: batch, expected: 0).isEmpty)
    }

    @Test(
        "An invalid response version in a batch is not attributed to the peer's request",
        arguments: [
            #"{"id":5,"result":{}}"#,
            #"{"jsonrpc":"1.0","id":"r","error":{"code":-32603,"message":"failed"}}"#,
        ])
    func batchInvalidResponseVersion(_ response: String) async throws {
        let batch = "[\(response)," + #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}]"#
        let replies = try await replies(to: batch)
        let items = try #require(replies.first?.arrayValue)
        #expect(items.count == 2)
        expectWire(
            try #require(items.first),
            matches: ["jsonrpc": "2.0", "id": .null, "error": ["code": -32600]])
        #expect(items.last?.objectValue?["id"] == 2)
        #expect(items.last?.objectValue?["result"] != nil)
    }

    @Test("A response in a batch answers the server's pending request, with or without a method", arguments: [false, true])
    @available(*, deprecated, message: "listRoots is deprecated by SEP-2577")
    func batchedResponseResumesRequest(withMethod: Bool) async throws {
        let server = await makeServer()
        let (peer, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        try await peer.connect()
        var messages = await peer.receive().makeAsyncIterator()
        try await peer.send(
            Data(
                #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"c","version":"1"}}}"#
                    .utf8))
        #expect(try decode(try await messages.next()).objectValue?["id"] == "init")
        try await peer.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        let answered = Inbox()
        let roots = Task {
            for root in try await server.listRoots() { await answered.add(.string(root.uri)) }
        }
        let request = try decode(try await messages.next())
        #expect(request.objectValue?["method"] == .string(ListRoots.name))
        let id = try #require(request.objectValue?["id"])
        var response: [String: Value] = [
            "jsonrpc": "2.0", "id": id, "result": ["roots": [["uri": "file:///work", "name": "work"]]],
        ]
        // A `method` beside the result is ignored, as for a single message.
        if withMethod { response["method"] = .string(ListRoots.name) }
        let answer = Value.array([
            .object(response),
            ["jsonrpc": "2.0", "id": "sentinel", "method": "ping"],
        ])
        try await peer.send(try JSONEncoder().encode(answer))

        // The batch's only reply answers the ping.
        let reply = try #require(try decode(try await messages.next()).arrayValue)
        #expect(reply.count == 1)
        #expect(reply.first?.objectValue?["id"] == "sentinel")
        let deadline = ContinuousClock.now + .seconds(5)
        while await answered.values.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await answered.values == ["file:///work"])
        await peer.disconnect()
        // Fails a listRoots call still waiting.
        await server.stop()
        _ = await roots.result
    }

    @Test(
        "An unreadable answer fails the server's pending request and gets -32600 with a null id",
        arguments: [
            // No `jsonrpc`.
            #"{"id":ID,"result":{"roots":[]}}"#,
            // An error without its `code`.
            #"{"jsonrpc":"2.0","id":ID,"error":{"message":"x"}}"#,
            // A number no `Value` holds.
            #"{"jsonrpc":"2.0","id":ID,"result":{"roots":[],"x":1e400}}"#,
        ], [false, true])
    @available(*, deprecated, message: "listRoots is deprecated by SEP-2577")
    func unreadableAnswerFailsRequest(_ template: String, batched: Bool) async throws {
        let server = await makeServer()
        let (peer, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        try await peer.connect()
        var messages = await peer.receive().makeAsyncIterator()
        try await peer.send(
            Data(
                #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"c","version":"1"}}}"#
                    .utf8))
        #expect(try decode(try await messages.next()).objectValue?["id"] == "init")
        try await peer.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        let roots = Task { try await server.listRoots() }
        let request = try decode(try await messages.next())
        let id = String(decoding: try JSONEncoder().encode(try #require(request.objectValue?["id"])), as: UTF8.self)
        let answer = template.replacingOccurrences(of: "ID", with: id)
        try await peer.send(Data((batched ? "[\(answer)]" : answer).utf8))

        let reply = try decode(try await messages.next())
        expectWire(
            try #require(batched ? reply.arrayValue?.first : reply),
            matches: ["jsonrpc": "2.0", "id": .null, "error": ["code": -32600]])
        let result = await outcome(within: .seconds(5)) { try await roots.value }
        #expect(!result.didTimeOut, "listRoots never completed")
        #expect(result.mcpError == .internalError("The client sent an invalid response"))
        await peer.disconnect()
        await server.stop()
    }
}

@Suite("Request ids over the stateless HTTP transport", .timeLimit(.minutes(2)))
struct StatelessHTTPRequestIDTests {
    private func post(_ body: String, headers extra: [String: String] = [:]) async throws -> HTTPResponse {
        try #require(try await post(body, headers: extra, within: .seconds(30)), "No answer within 30 seconds")
    }

    /// Like `post`, but returns `nil` when `handleRequest` has not returned
    /// within `limit`: a request nothing answers waits until the transport
    /// stops.
    private func post(
        _ body: String, headers extra: [String: String] = [:], within limit: Duration
    ) async throws -> HTTPResponse? {
        let server = await makeServer()
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        var headers = [
            "Content-Type": "application/json", "Accept": "application/json",
            HTTPHeaderName.protocolVersion: "2025-11-25",
        ]
        headers.merge(extra) { $1 }
        let request = HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8))
        let result = await outcome(within: limit) { await transport.handleRequest(request) }
        await server.stop()
        // Ends an exchange still waiting, so a timed-out `handleRequest` returns.
        await transport.disconnect()
        guard case .returned(let response) = result else { return nil }
        return response
    }

    @Test("A valid id is echoed", arguments: validIDs.indices)
    func validID(_ index: Int) async throws {
        let (json, echo) = validIDs[index]
        let response = try await post(#"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list"}"#)
        #expect(response.statusCode == 200)
        let body = try decode(response.bodyData)
        #expect(body.objectValue?["id"] == echo)
        #expect(body.objectValue?["result"] != nil)
    }

    @Test("An empty string id is served at 2026-07-28")
    func emptyStringStateless() async throws {
        let body =
            #"{"jsonrpc":"2.0","id":"","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        let response = try await post(
            body, headers: [HTTPHeaderName.protocolVersion: "2026-07-28", MCPRequestHeaders.method: "tools/list"])
        #expect(response.statusCode == 200)
        #expect(try decode(response.bodyData).objectValue?["id"] == "")
    }

    @Test("An invalid id gets 400 and -32600 with a null id", arguments: invalidIDs + ["1e400"])
    func invalidID(_ json: String) async throws {
        let response = try await post(#"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list"}"#)
        #expect(response.statusCode == 400)
        let body = try decode(response.bodyData)
        #expect(body.objectValue?["id"] == .null)
        #expect(body.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("An invalid jsonrpc gets 400 and -32600", arguments: invalidVersions)
    func invalidVersion(_ body: String) async throws {
        let response = try await post(body)
        #expect(response.statusCode == 400)
        let decoded = try decode(response.bodyData)
        #expect(decoded.objectValue?["id"] == 1)
        #expect(decoded.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test("No jsonrpc and a null id gets 400, not 202")
    func noVersionNullID() async throws {
        let response = try await post(#"{"id":null,"method":"tools/list"}"#)
        #expect(response.statusCode == 400)
        #expect(try decode(response.bodyData).objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test(
        "A request that also has a result or an error that do not read as a response gets 400 and -32600 with its id",
        arguments: [#""error":5"#, #""error":{}"#, #""error":{"message":"x"}"#], [false, true])
    func answerMember(_ member: String, stateless: Bool) async throws {
        let response = try await postAnswerMember(member, stateless: stateless)
        #expect(response.statusCode == 400)
        let decoded = try decode(response.bodyData)
        #expect(decoded.objectValue?["id"] == "x1")
        #expect(decoded.objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(
            decoded.objectValue?["error"]?.objectValue?["message"]
                == "Invalid Request: result and error must not appear in a request")
    }

    @Test(
        "A request that also has a result or an error that read as a response is accepted as one",
        arguments: [
            #""result":{}"#, #""result":null"#, #""error":{"code":-32603,"message":"x"}"#,
            #""result":{},"error":5"#,
        ], [false, true])
    func responseMember(_ member: String, stateless: Bool) async throws {
        let response = try await postAnswerMember(member, stateless: stateless)
        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)
    }

    /// POSTs a `tools/list` with `member` beside its `id`, at 2026-07-28
    /// when `stateless` and 2025-11-25 otherwise.
    private func postAnswerMember(_ member: String, stateless: Bool) async throws -> HTTPResponse {
        let params =
            stateless
            ? #","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}"#
            : ""
        let body = #"{"jsonrpc":"2.0","id":"x1","method":"tools/list"\#(params),\#(member)}"#
        let headers =
            stateless ? [HTTPHeaderName.protocolVersion: "2026-07-28", MCPRequestHeaders.method: "tools/list"] : [:]
        return try #require(
            try await post(body, headers: headers, within: .seconds(5)), "No answer within 5 seconds")
    }

    @Test("A request with a result or an error is accepted and reaches the server only when it reads as a response")
    func answerMemberReachesServer() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        let headers = [
            "Content-Type": "application/json", "Accept": "application/json",
            HTTPHeaderName.protocolVersion: "2025-11-25",
        ]
        // The first reads as a response, so it is accepted and given to the
        // server. The second does not, and is refused. The third, a request
        // whose `id` cannot be read, is refused for its `id`. Neither of
        // those is given to the server.
        let answer = Data(#"{"jsonrpc":"2.0","id":"r1","method":"m","result":{}}"#.utf8)
        let request = Data(#"{"jsonrpc":"2.0","id":"r2","method":"m","error":5}"#.utf8)
        let nullID = Data(#"{"jsonrpc":"2.0","id":null,"method":"m","result":{}}"#.utf8)
        var statuses: [Int] = []
        for body in [answer, request, nullID] {
            statuses.append(
                await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: body)).statusCode)
        }
        await transport.disconnect()
        #expect(statuses == [202, 400, 400])
        var received: [Data] = []
        do {
            for try await data in await transport.receive() { received.append(data) }
        } catch {}
        #expect(received == [answer])
    }
}

@Suite("Request ids over the stateful HTTP transport")
struct StatefulHTTPRequestIDTests {
    @Test("An invalid id gets 400 and -32600 with a null id", arguments: invalidIDs + ["1e400"])
    func invalidID(_ json: String) async throws {
        let transport = StatefulHTTPServerTransport(validators: [])
        try await transport.connect()
        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
                body: Data(#"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list"}"#.utf8)))
        #expect(response.statusCode == 400)
        let body = try decode(response.bodyData)
        #expect(body.objectValue?["id"] == .null)
        #expect(body.objectValue?["error"]?.objectValue?["code"] == -32600)
        await transport.disconnect()
    }

    @Test("An invalid jsonrpc gets 400 and -32600 with the request's id", arguments: invalidVersions)
    func invalidVersion(_ line: String) async throws {
        let transport = StatefulHTTPServerTransport(validators: [])
        try await transport.connect()
        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
                body: Data(line.utf8)))
        #expect(response.statusCode == 400)
        let body = try decode(response.bodyData)
        #expect(body.objectValue?["id"] == 1)
        #expect(body.objectValue?["error"]?.objectValue?["code"] == -32600)
        await transport.disconnect()
    }

    @Test("A cancellation names a request by the id its classification reads", arguments: validIDs.indices)
    func cancelledIDMatchesRequestID(_ index: Int) throws {
        let json = validIDs[index].json
        guard case .request(let requested, _)? = JSONRPCMessageKind(
            data: Data(#"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list"}"#.utf8))
        else {
            Issue.record("not a request")
            return
        }
        let cancelled = JSONRPCMessageKind.cancelledRequestID(
            in: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(json)}}"#.utf8))
        #expect(cancelled == requested)
    }

    @Test("Classification by the presence of id, not its type")
    func classification() {
        func kind(_ json: String) -> JSONRPCMessageKind? { JSONRPCMessageKind(data: Data(json.utf8)) }
        if case .notification? = kind(#"{"jsonrpc":"2.0","method":"m"}"#) {} else { Issue.record("notification") }
        if case .request(let id, _)? = kind(#"{"jsonrpc":"2.0","id":"","method":"m"}"#) {
            #expect(id == .string(""))
        } else {
            Issue.record("empty string id")
        }
        for id in invalidIDs {
            if case .invalid? = kind(#"{"jsonrpc":"2.0","id":\#(id),"method":"m"}"#) {} else { Issue.record("\(id)") }
        }
        if case .invalid? = kind(#"{"id":1,"method":"m"}"#) {} else { Issue.record("no jsonrpc") }
    }

    @Test("Classification keeps the type of an id: 1 and \"1\" are different ids")
    func classificationKeepsIDType() throws {
        func kind(_ json: String) -> JSONRPCMessageKind? { JSONRPCMessageKind(data: Data(json.utf8)) }
        for (json, id) in [("1", ID.number(1)), (#""1""#, ID.string("1"))] {
            if case .request(let read, _)? = kind(#"{"jsonrpc":"2.0","id":\#(json),"method":"m"}"#) {
                #expect(read == id)
            } else {
                Issue.record("request \(json)")
            }
            if case .response(let read?)? = kind(#"{"jsonrpc":"2.0","id":\#(json),"result":{}}"#) {
                #expect(read == id)
            } else {
                Issue.record("response \(json)")
            }
            if case .invalidResponse(let read)? = kind(#"{"id":\#(json),"result":{}}"#) {
                #expect(read == id)
            } else {
                Issue.record("invalid response \(json)")
            }
            let cancelled = JSONRPCMessageKind.cancelledRequestID(
                in: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(json)}}"#.utf8))
            #expect(cancelled == id)
        }
        // A JSON `true` is no id, though it reads as an `NSNumber`.
        for json in ["1", #""1""#, "true"] {
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(#"{"id":\#(json)}"#.utf8)) as? [String: Any])
            #expect(
                JSONRPCMessageKind.extractID(from: object)
                    == ["1": ID.number(1), #""1""#: ID.string("1")][json], "\(json)")
        }
    }

    @Test(
        "A request that also has a result or an error that do not read as a response gets 400 and -32600 with its id, and no stream",
        arguments: [#""error":5"#, #""error":{}"#, #""error":{"message":"x"}"#])
    func answerMember(_ member: String) async throws {
        let (response, context) = try await postAnswerMember(member)
        #expect(response.statusCode == 400)
        #expect(context == nil)
        let body = try decode(response.bodyData)
        #expect(body.objectValue?["id"] == "x1")
        #expect(body.objectValue?["error"]?.objectValue?["code"] == -32600)
    }

    @Test(
        "A request that also has a result or an error that read as a response is accepted as one, with no stream",
        arguments: [
            #""result":{}"#, #""result":null"#, #""error":{"code":-32603,"message":"x"}"#,
            #""result":{},"error":5"#,
        ])
    func responseMember(_ member: String) async throws {
        let (response, context) = try await postAnswerMember(member)
        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)
        #expect(context == nil)
    }

    /// POSTs a `tools/list` with `member` beside its `id`, and returns the
    /// answer and the request context the transport kept for that `id`.
    private func postAnswerMember(_ member: String) async throws -> (HTTPResponse, HTTPRequest?) {
        let transport = StatefulHTTPServerTransport(validators: [])
        try await transport.connect()
        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
                body: Data(#"{"jsonrpc":"2.0","id":"x1","method":"tools/list",\#(member)}"#.utf8)))
        // Read before disconnecting, which drops every request's context.
        let context = await transport.httpRequest(for: .string("x1"))
        await transport.disconnect()
        return (response, context)
    }

    @Test("An initialize that also has a result opens no session", arguments: [false, true])
    func initializeWithAnswerMember(defaultValidators: Bool) async throws {
        let transport =
            defaultValidators
            ? StatefulHTTPServerTransport()
            : StatefulHTTPServerTransport(validators: [])
        try await transport.connect()
        func post(_ body: String) async -> HTTPResponse {
            await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
                    body: Data(body.utf8)))
        }
        let mixed = await post(#"{"jsonrpc":"2.0","id":1,"method":"initialize","result":{}}"#)
        // It reads as a response, which is accepted without a session. With
        // the default validators the session validator refuses it first.
        #expect(mixed.statusCode == (defaultValidators ? 400 : 202))
        #expect(mixed.headers[HTTPHeaderName.sessionID] == nil)
        let initialize = await post(
            #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        #expect(initialize.statusCode == 200)
        #expect(initialize.headers[HTTPHeaderName.sessionID] != nil)
        await transport.disconnect()
    }

    @Test("A method with an id and a result or an error is a response when it reads as one, else invalid")
    func classificationOfAnswerMembers() {
        func kind(_ json: String) -> JSONRPCMessageKind? { JSONRPCMessageKind(data: Data(json.utf8)) }
        let responses = [
            #""result":{}"#, #""result":null"#, #""error":{"code":-32603,"message":"x"}"#,
            #""result":{},"error":{"code":-32603,"message":"x"}"#, #""result":{},"error":5"#,
        ]
        let invalid = [#""error":5"#, #""error":{}"#, #""error":{"message":"x"}"#]
        for member in responses + invalid {
            for (json, id) in [(#""x1""#, ID.string("x1")), ("7", ID.number(7))] {
                let message = #"{"jsonrpc":"2.0","id":\#(json),"method":"m",\#(member)}"#
                switch kind(message) {
                case .response(let read)? where responses.contains(member):
                    #expect(read == id)
                case .invalid(let method, let read, let reason)? where invalid.contains(member):
                    #expect(method == "m")
                    #expect(read == id)
                    #expect(reason == InvalidRequestReason.resultOrError)
                default:
                    Issue.record("id \(json) with \(member)")
                }
            }
            // An id that cannot be read keeps its own reason.
            for (json, value) in [("null", Value.null), ("true", Value.bool(true))] {
                if case .invalid(_, .none, let reason)? = kind(
                    #"{"jsonrpc":"2.0","id":\#(json),"method":"m",\#(member)}"#)
                {
                    #expect(reason == InvalidRequestReason.id(value))
                } else {
                    Issue.record("id \(json) with \(member)")
                }
            }
            // Without an id the message stays a notification.
            if case .notification? = kind(#"{"jsonrpc":"2.0","method":"m",\#(member)}"#) {} else {
                Issue.record("no id with \(member)")
            }
        }
    }
}

@Suite("Request ids in Client", .timeLimit(.minutes(2)))
struct ClientRequestIDTests {
    /// A handshake client connected to `transport`, whose server has tools.
    private func connect(_ transport: MockTransport) async throws -> Client {
        let client = Client(name: "c", version: "1", configuration: .handshake)
        let answer = Task {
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
        _ = try await client.connect(transport: transport)
        try await answer.value
        return client
    }

    @Test("Responses to canonically equivalent string ids reach their own requests")
    func canonicallyEquivalentIDs() async throws {
        let transport = MockTransport()
        let client = try await connect(transport)
        let precomposed = try await client.send(ListTools.request(.init(), id: .string("\u{E9}")))
        let decomposed = try await client.send(ListTools.request(.init(), id: .string("e\u{301}")))

        // Answered in the other order, each naming its request by its scalars.
        for (id, name) in [("e\\u0301", "decomposed"), ("\\u00e9", "precomposed")] {
            await transport.queue(
                data: Data(
                    #"{"jsonrpc":"2.0","id":"\#(id)","result":{"tools":[{"name":"\#(name)","inputSchema":{"type":"object"}}]}}"#
                        .utf8))
        }
        let first = await outcome(within: .seconds(10)) { try await precomposed.value }
        let second = await outcome(within: .seconds(10)) { try await decomposed.value }
        guard case .returned(let firstTools) = first, case .returned(let secondTools) = second else {
            Issue.record("Not both answered: \(first), \(second)")
            await client.disconnect()
            return
        }
        #expect(firstTools.tools.map(\.name) == ["precomposed"])
        #expect(secondTools.tools.map(\.name) == ["decomposed"])
        await client.disconnect()
    }
}
