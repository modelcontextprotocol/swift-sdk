import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

// MARK: - Test Helpers

private struct FixedSessionIDGenerator: SessionIDGenerator {
    let sessionID: String
    func makeSessionID() -> String { sessionID }
}

private struct WeakBox<T: AnyObject> {
    weak var value: T?
}

private func makeInitializeBody(id: String = "1", protocolVersion: String = "2025-11-25") -> Data {
    let json: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "method": "initialize",
        "params": [
            "protocolVersion": protocolVersion,
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "test", "version": "1.0"],
        ] as [String: Any],
    ]
    return try! JSONSerialization.data(withJSONObject: json)
}

private func makeNotificationBody(method: String = "notifications/initialized") -> Data {
    let json: [String: Any] = ["jsonrpc": "2.0", "method": method]
    return try! JSONSerialization.data(withJSONObject: json)
}

private func makeRequestBody(id: String = "2", method: String = "tools/list") -> Data {
    let json: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": [:] as [String: Any],
    ]
    return try! JSONSerialization.data(withJSONObject: json)
}

private func makeResponseBody(id: String = "2") -> Data {
    let json: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "result": ["tools": []] as [String: Any],
    ]
    return try! JSONSerialization.data(withJSONObject: json)
}

private func makeStatefulPOSTRequest(
    body: Data,
    sessionID: String? = nil,
    authorization: String? = nil,
    protocolVersion: String? = nil
) -> HTTPRequest {
    var headers: [String: String] = [
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
    ]
    if let sessionID {
        headers["Mcp-Session-Id"] = sessionID
    }
    if let authorization {
        headers[HTTPHeaderName.authorization] = authorization
    }
    if let protocolVersion {
        headers[HTTPHeaderName.protocolVersion] = protocolVersion
    }
    return HTTPRequest(method: "POST", headers: headers, body: body)
}

private func makeGETRequest(
    sessionID: String,
    lastEventID: String? = nil,
    protocolVersion: String? = nil
) -> HTTPRequest {
    var headers: [String: String] = [
        "Accept": "text/event-stream",
        "Mcp-Session-Id": sessionID,
    ]
    if let lastEventID {
        headers["Last-Event-ID"] = lastEventID
    }
    if let protocolVersion {
        headers[HTTPHeaderName.protocolVersion] = protocolVersion
    }
    return HTTPRequest(method: "GET", headers: headers)
}

private func makeDELETERequest(sessionID: String) -> HTTPRequest {
    HTTPRequest(
        method: "DELETE",
        headers: ["Mcp-Session-Id": sessionID]
    )
}

private func makeStatelessPOSTRequest(
    body: Data,
    accept: String = "application/json"
) -> HTTPRequest {
    HTTPRequest(
        method: "POST",
        headers: [
            "Content-Type": "application/json",
            "Accept": accept,
        ],
        body: body
    )
}

private func makeStatefulTransport(
    sessionIDGenerator: any SessionIDGenerator = UUIDSessionIDGenerator()
) -> StatefulHTTPServerTransport {
    StatefulHTTPServerTransport(
        sessionIDGenerator: sessionIDGenerator,
        validators: []
    )
}

private let authResourceMetadataURL =
    URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource/mcp")!
private let authResourceIdentifier = URL(string: "https://mcp.example.com/mcp")!

private func makeAuthenticatedStatefulTransport(
    challengeScopes: Set<String>? = nil,
    tokenVerifier: @escaping BearerTokenValidator.TokenVerifier
) -> StatefulHTTPServerTransport {
    let validator = BearerTokenValidator(
        resourceMetadataURL: authResourceMetadataURL,
        resourceIdentifier: authResourceIdentifier,
        tokenVerifier: tokenVerifier,
        challengeScopeProvider: { _, _ in challengeScopes }
    )
    return StatefulHTTPServerTransport(
        validators: [
            validator,
            SessionValidator(),
        ]
    )
}

private func makeStatelessTransport() -> StatelessHTTPServerTransport {
    StatelessHTTPServerTransport(
        validators: []
    )
}

private let invalidMessageBodies: [(String, Int)] = [
    (#"{"not_a_valid_request":true}"#, -32600),
    (#"{"jsonrpc":"2.0","id":7}"#, -32600),
    (#"{"jsonrpc":"2.0","id":"request"}"#, -32600),
    (#"{"jsonrpc":"2.0","method":42}"#, -32600),
    (#"{"id":1,"result":{}}"#, -32600),
    (#"{"jsonrpc":"1.0","id":1,"result":{}}"#, -32600),
    (#"{"jsonrpc":null,"id":1,"result":{}}"#, -32600),
    (#"{"jsonrpc":2.0,"id":1,"result":{}}"#, -32600),
    (#"{"id":"r","error":{"code":-32603,"message":"failed"}}"#, -32600),
    (#"{"jsonrpc":"1.0","id":"r","error":{"code":-32603,"message":"failed"}}"#, -32600),
    // Only an error without a `result` may answer with `"id": null` (JSON-RPC 2.0 §5).
    (#"{"jsonrpc":"2.0","id":null,"result":{}}"#, -32600),
    (#"{"jsonrpc":"2.0","id":null,"result":{},"error":{"code":-32700,"message":"Parse error"}}"#, -32600),
    (#"{"jsonrpc":"2.0","id":null,"result":1e400,"error":{"code":-32700,"message":"Parse error"}}"#, -32600),
    (#"{"jsonrpc":"1.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#, -32600),
    ("{}", -32600),
    ("[]", -32600),
    ("[1,2,3]", -32600),
    (#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#, -32600),
    ("null", -32600),
    ("true", -32600),
    ("false", -32600),
    ("42", -32600),
    ("1.5", -32600),
    (#""text""#, -32600),
    ("not valid json{", -32700),
    (#"{"jsonrpc":"2.0","id":7"#, -32700),
    ("[1,", -32700),
    ("true false", -32700),
    (" \n\t", -32700),
]

private let validResponseBodies = [
    #"{"jsonrpc":"2.0","id":1,"result":{}}"#,
    #"{"jsonrpc":"2.0","id":"r","error":{"code":-32603,"message":"failed"}}"#,
    // The answer to a request whose id could not be read (JSON-RPC 2.0 §5).
    #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#,
]

/// An answer with a valid shape whose content `Server` cannot read: an error
/// without its `code`. The transports read the shape of a message only, so
/// its POST gets 202; `Server` then fails the request it names.
private let unreadableAnswerBody = #"{"jsonrpc":"2.0","id":"r","error":{"message":"failed"}}"#

/// Drains an SSE stream, collecting raw SSE chunks.
private actor ChunkCollector {
    var chunks: [Data] = []
    func append(_ data: Data) { chunks.append(data) }
    func getChunks() -> [Data] { chunks }
}

private func drainSSEStream(
    _ response: HTTPResponse,
    maxChunks: Int = 10,
    timeout: Duration = .seconds(2)
) async -> [Data] {
    guard case .stream(let stream) = response.body else { return [] }
    let collector = ChunkCollector()
    let task = Task {
        for try await chunk in stream {
            await collector.append(chunk)
            if await collector.getChunks().count >= maxChunks { break }
        }
    }
    // Wait for stream to finish or timeout
    try? await Task.sleep(for: timeout)
    task.cancel()
    return await collector.getChunks()
}

/// Initializes a stateful transport session and returns the session ID.
/// Spawns a background task to consume the receive stream and send the init response.
private func initializeSession(
    transport: StatefulHTTPServerTransport,
    sessionID: String? = nil,
    authorization: String? = nil,
    protocolVersion: String = "2025-11-25"
) async throws -> String {
    try await transport.connect()

    let initBody = makeInitializeBody(protocolVersion: protocolVersion)

    // Background task: read the init request from receive() and send back a response
    let respondTask = Task {
        let stream = await transport.receive()
        for try await data in stream {
            // Check if this is the initialize request
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let method = json["method"] as? String, method == "initialize",
                let id = json["id"]
            {
                let idString: String
                if let s = id as? String { idString = s }
                else if let n = id as? Int { idString = String(n) }
                else { continue }

                let responseJSON: [String: Any] = [
                    "jsonrpc": "2.0",
                    "id": idString,
                    "result": [
                        "protocolVersion": protocolVersion,
                        "serverInfo": ["name": "test", "version": "1.0"],
                        "capabilities": [:] as [String: Any],
                    ] as [String: Any],
                ]
                let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
                try await transport.send(responseData)
                return
            }
        }
    }

    let response = await transport.handleRequest(
        makeStatefulPOSTRequest(body: initBody, authorization: authorization)
    )

    // Extract session ID
    guard let sid = response.headers[HTTPHeaderName.sessionID] else {
        throw MCPError.internalError("No session ID in init response")
    }

    // Drain the SSE stream so the response task can complete
    if case .stream(let stream) = response.body {
        Task { for try await _ in stream {} }
    }

    // Wait for the respond task
    try? await respondTask.value

    return sid
}

/// The JSON-RPC messages an SSE response delivers, in order.
private actor SSEMessages {
    private(set) var messages: [Value] = []
    private(set) var firstEventID: String?
    private(set) var isFinished = false
    private var reader: Task<Void, Never>?

    /// Starts reading `response`, which must be an SSE stream.
    func read(_ response: HTTPResponse) {
        guard case .stream(let stream) = response.body else { return }
        reader = Task {
            defer { self.markFinished() }
            do {
                for try await chunk in stream {
                    for line in String(decoding: chunk, as: UTF8.self).split(separator: "\n") {
                        if line.hasPrefix("id:") {
                            self.recordEventID(line.dropFirst(3).trimmingCharacters(in: .whitespaces))
                        } else if line.hasPrefix("data: ") {
                            if let message = try? JSONDecoder().decode(Value.self, from: Data(line.dropFirst(6).utf8)) {
                                self.append(message)
                            }
                        }
                    }
                }
            } catch {}
        }
    }

    private func recordEventID(_ id: String) {
        if firstEventID == nil { firstEventID = id }
    }

    private func markFinished() { isFinished = true }

    private func append(_ message: Value) { messages.append(message) }

    /// The methods of the messages so far, `"result"` for a response.
    var methods: [String] {
        messages.map { $0.objectValue?["method"]?.stringValue ?? ($0.objectValue?["result"] != nil ? "result" : "?") }
    }

    func first(method: String) -> Value? {
        messages.first { $0.objectValue?["method"]?.stringValue == method }
    }

    func stop() { reader?.cancel() }
}

/// A server whose `tools/call` handler asks for elicitation in an
/// unstructured task, which keeps the handler's context, and returns once
/// that task ends. The test cancels the task from outside the handler.
private actor HeldElicitation {
    private var task: Task<CreateElicitation.Result, Error>?

    func hold(_ task: Task<CreateElicitation.Result, Error>) { self.task = task }
    var isHeld: Bool { task != nil }
    func cancel() { task?.cancel() }

    static func makeServer(holding held: HeldElicitation) async -> Server {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            let elicitation = Task {
                try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            }
            await held.hold(elicitation)
            _ = try? await elicitation.value
            return CallTool.Result(content: [])
        }
        return server
    }
}

// MARK: - StatefulHTTPServerTransport Tests

@Suite("StatefulHTTPServerTransport Tests")
struct StatefulHTTPServerTransportTests {

    // MARK: - Lifecycle

    @Test("Connect succeeds")
    func testConnectSucceeds() async throws {
        let transport = makeStatefulTransport()
        try await transport.connect()
        await transport.disconnect()
    }

    @Test("Double connect throws alreadyConnected")
    func testDoubleConnectThrows() async throws {
        let transport = makeStatefulTransport()
        try await transport.connect()
        await #expect(throws: MCPError.alreadyConnected) {
            try await transport.connect()
        }
        await transport.disconnect()
    }

    @Test("Send after disconnect throws connectionClosed")
    func testSendAfterDisconnectThrows() async throws {
        let transport = makeStatefulTransport()
        try await transport.connect()
        await transport.disconnect()
        do {
            try await transport.send(Data("test".utf8))
            Issue.record("Expected connectionClosed error")
        } catch let error as MCPError {
            #expect(error == .connectionClosed)
        }
    }

    // MARK: - POST Initialize

    @Test("Initialize creates session and returns SSE stream")
    func testInitializeCreatesSession() async throws {
        let transport = makeStatefulTransport(
            sessionIDGenerator: FixedSessionIDGenerator(sessionID: "test-session-42")
        )
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody())
        )

        #expect(response.statusCode == 200)
        #expect(response.headers[HTTPHeaderName.sessionID] == "test-session-42")

        if case .stream = response.body {
            // Expected
        } else {
            Issue.record("Expected .stream response, got \(response)")
        }

        // Drain stream
        if case .stream(let stream) = response.body {
            Task { for try await _ in stream {} }
        }
        await transport.disconnect()
    }

    @Test(
        "Initialize primes its stream by the negotiated revision",
        arguments: [
            ("2026-07-28", true), ("2025-11-25", true), ("2025-03-26", true),
            ("2024-11-05", false), ("2024-01-01", false),
        ])
    func testInitializePriming(requested: String, primed: Bool) async throws {
        let transport = makeStatefulTransport()
        try await transport.connect()
        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody(protocolVersion: requested)))
        guard case .stream(let stream) = response.body else {
            Issue.record("Expected .stream response, got \(response)")
            return
        }
        // Nothing answers the request, so the only possible chunk is the priming event.
        let reader = Task { () -> String? in
            for try await chunk in stream { return String(decoding: chunk, as: UTF8.self) }
            return nil
        }
        let timer = Task {
            try await Task.sleep(for: .milliseconds(300))
            reader.cancel()
        }
        let first = try? await reader.value
        timer.cancel()
        #expect((first?.hasPrefix("id:") ?? false) == primed, "first chunk: \(first ?? "none")")
        await transport.disconnect()
    }

    @Test(
        "OWS-padded 2024-11-05 headers suppress priming on POST, GET and resumed streams",
        .timeLimit(.minutes(2)),
        arguments: ["2024-11-05", " 2024-11-05 ", " \t2024-11-05\t "], ["post", "get", "resume"]
    )
    func testPaddedHandshakeSuppressesPriming(version: String, path: String) async throws {
        let transport = StatefulHTTPServerTransport(validators: [ProtocolVersionValidator()])
        let sessionID = try await initializeSession(transport: transport, protocolVersion: "2024-11-05")
        defer { Task { await transport.disconnect() } }
        let requestID = "ows-handshake"
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8)
        let response: HTTPResponse
        if path == "get" {
            response = await transport.handleRequest(makeGETRequest(sessionID: sessionID, protocolVersion: version))
            try await transport.send(notification)
        } else if path == "post" {
            response = await transport.handleRequest(makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID), sessionID: sessionID, protocolVersion: version))
            try await transport.send(makeResponseBody(id: requestID))
        } else {
            // Seed an open request stream with a real event, then resume after that event.
            let original = await transport.handleRequest(makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID), sessionID: sessionID, protocolVersion: "2024-11-05"))
            guard case .stream(let originalStream) = original.body else {
                Issue.record("Expected original POST stream")
                return
            }
            try await transport.send(notification, options: .init(relatedRequestID: .string(requestID)))
            var originalIterator = originalStream.makeAsyncIterator()
            let event = String(decoding: try #require(try await originalIterator.next()), as: UTF8.self)
            let idLine = try #require(event.split(separator: "\n").first { $0.hasPrefix("id: ") })
            let eventID = String(idLine.dropFirst(4))
            await transport.closeSSEStream(for: .string(requestID))
            response = await transport.handleRequest(makeGETRequest(
                sessionID: sessionID, lastEventID: eventID, protocolVersion: version))
            try await transport.send(makeResponseBody(id: requestID))
        }
        #expect(response.statusCode == 200)
        guard case .stream(let stream) = response.body else {
            Issue.record("Expected SSE stream")
            return
        }
        var iterator = stream.makeAsyncIterator()
        let first = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
        // The first chunk must be the real message, never an empty-data priming event.
        #expect(first.contains(path == "get" ? "notifications/tools/list_changed" : "result"))
        #expect(!first.contains("data: \n\n"))
    }

    @Test("Initialize with invalid session ID returns 500")
    func testInitializeWithInvalidSessionIDReturns500() async throws {
        // Control character \t is 0x09, outside valid range 0x21-0x7E
        let transport = makeStatefulTransport(
            sessionIDGenerator: FixedSessionIDGenerator(sessionID: "bad\tsession")
        )
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody())
        )

        #expect(response.statusCode == 500)
    }

    @Test("Custom SessionIDGenerator is used")
    func testCustomSessionIDGenerator() async throws {
        let transport = makeStatefulTransport(
            sessionIDGenerator: FixedSessionIDGenerator(sessionID: "custom-id-abc")
        )
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody())
        )

        #expect(response.headers[HTTPHeaderName.sessionID] == "custom-id-abc")

        if case .stream(let stream) = response.body {
            Task { for try await _ in stream {} }
        }
        await transport.disconnect()
    }

    @Test("Default UUIDSessionIDGenerator produces valid session ID")
    func testDefaultGeneratorProducesUUID() async throws {
        let transport = makeStatefulTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody())
        )

        let sessionID = response.headers[HTTPHeaderName.sessionID]
        #expect(sessionID != nil)
        // UUID format: 8-4-4-4-12 hex chars
        if let sid = sessionID {
            #expect(sid.count == 36)
            #expect(sid.contains("-"))
        }

        if case .stream(let stream) = response.body {
            Task { for try await _ in stream {} }
        }
        await transport.disconnect()
    }

    // MARK: - POST Notification

    @Test("Notification returns 202 Accepted")
    func testNotificationReturns202() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeNotificationBody(),
                sessionID: sessionID
            )
        )

        #expect(response.statusCode == 202)
        await transport.disconnect()
    }

    @Test("Notification yields to receive stream")
    func testNotificationYieldsToReceive() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let notificationBody = makeNotificationBody(method: "notifications/test")

        // Start receiving
        let receiveTask = Task<Data?, any Error> {
            let stream = await transport.receive()
            for try await data in stream {
                // Skip init request if still in stream
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let method = json["method"] as? String, method == "notifications/test"
                {
                    return data
                }
            }
            return nil
        }

        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(body: notificationBody, sessionID: sessionID)
        )

        let received = try await receiveTask.value
        #expect(received != nil)

        await transport.disconnect()
    }

    // MARK: - POST Request/Response

    @Test("POST request returns SSE stream")
    func testRequestReturnsSSEStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: "req-1"),
                sessionID: sessionID
            )
        )

        #expect(response.statusCode == 200)
        if case .stream = response.body {
            // Expected
        } else {
            Issue.record("Expected .stream response")
        }

        if case .stream(let stream) = response.body {
            Task { for try await _ in stream {} }
        }
        await transport.disconnect()
    }

    @Test("Response is routed to matching request SSE stream")
    func testResponseRoutedToRequestStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "route-test-1"

        // POST a request
        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID, method: "tools/list"),
                sessionID: sessionID
            )
        )

        guard case .stream(let stream) = response.body else {
            Issue.record("Expected .stream response")
            return
        }

        // Collect SSE chunks in background
        let collectTask = Task {
            var chunks: [Data] = []
            for try await chunk in stream {
                chunks.append(chunk)
            }
            return chunks
        }

        // Consume the request from receive and send the response
        let responseBody = makeResponseBody(id: requestID)
        try await transport.send(responseBody)

        // Collect all SSE chunks
        let chunks = try await collectTask.value

        // Should have at least one chunk containing the response data
        let allText = chunks.map { String(decoding: $0, as: UTF8.self) }.joined()
        #expect(allText.contains("data:"))
        #expect(allText.contains(requestID))

        await transport.disconnect()
    }

    // MARK: - GET Stream

    @Test("GET returns standalone SSE stream")
    func testGetReturnsSSEStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID)
        )

        #expect(response.statusCode == 200)
        if case .stream = response.body {
            // Expected
        } else {
            Issue.record("Expected .stream response for GET")
        }

        if case .stream(let stream) = response.body {
            Task { for try await _ in stream {} }
        }
        await transport.disconnect()
    }

    @Test("Server-initiated message routed to GET stream")
    func testServerMessageRoutedToGetStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        // Open GET stream
        let getResponse = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID)
        )

        guard case .stream(let stream) = getResponse.body else {
            Issue.record("Expected .stream response for GET")
            return
        }

        // Collect chunks
        let collectTask = Task {
            var chunks: [Data] = []
            for try await chunk in stream {
                chunks.append(chunk)
                // priming + message
                if chunks.count >= 2 { break }
            }
            return chunks
        }

        // Send a notification (server-initiated)
        let notification: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "notifications/test",
            "params": [:] as [String: Any],
        ]
        let notifData = try JSONSerialization.data(withJSONObject: notification)
        try await transport.send(notifData)

        let chunks = try await collectTask.value
        let allText = chunks.map { String(decoding: $0, as: UTF8.self) }.joined()
        #expect(allText.contains("data:"))
        // JSONSerialization may escape "/" as "\/" in some configurations
        #expect(allText.contains("notifications/test") || allText.contains("notifications\\/test"))

        await transport.disconnect()
    }

    @Test("Related notification is routed to the request's SSE stream")
    func testRelatedNotificationRoutedToRequestStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let getResponse = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let getStream) = getResponse.body else {
            Issue.record("Expected .stream response for GET")
            return
        }
        let getTask = Task {
            var text = ""
            for try await chunk in getStream { text += String(decoding: chunk, as: UTF8.self) }
            return text
        }

        let requestID = "related-1"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID, method: "tools/call"),
                sessionID: sessionID
            )
        )
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        let postTask = Task {
            var text = ""
            for try await chunk in postStream { text += String(decoding: chunk, as: UTF8.self) }
            return text
        }

        let notification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/progress",
            "params": ["progressToken": "t", "progress": 1] as [String: Any],
        ])
        try await transport.send(notification, options: TransportSendOptions(relatedRequestID: .string(requestID)))
        let serverRequest = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": "srv-1", "method": "elicitation/create",
            "params": [:] as [String: Any],
        ])
        try await transport.send(serverRequest, options: TransportSendOptions(relatedRequestID: .string(requestID)))
        try await transport.send(makeResponseBody(id: requestID))

        let postText = try await postTask.value
        #expect(postText.contains("notifications") && postText.contains("progress"))
        #expect(postText.contains("srv-1"))
        #expect(postText.contains(requestID))

        await transport.disconnect()
        let getText = try await getTask.value
        #expect(!getText.contains("progress"))
        #expect(!getText.contains("srv-1"))
    }

    @Test("Message related to an answered request goes to the GET stream")
    func testRelatedMessageAfterResponseRoutedToGetStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "answered-1"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID)
        )
        if case .stream(let stream) = postResponse.body {
            _ = Task { for try await _ in stream {} }
        }
        try await transport.send(makeResponseBody(id: requestID))

        let getResponse = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let getStream) = getResponse.body else {
            Issue.record("Expected .stream response for GET")
            return
        }
        let getTask = Task {
            var text = ""
            for try await chunk in getStream {
                text += String(decoding: chunk, as: UTF8.self)
                if text.contains("late") { break }
            }
            return text
        }

        let notification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/message",
            "params": ["level": "info", "data": "late"] as [String: Any],
        ])
        try await transport.send(notification, options: TransportSendOptions(relatedRequestID: .string(requestID)))

        #expect(try await getTask.value.contains("late"))
        await transport.disconnect()
    }

    @Test("Related message is replayed after the request stream is closed")
    func testRelatedMessageReplayedAfterStreamClosed() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "resume-1"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID)
        )
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        var primingID: String?
        for try await chunk in postStream {
            let text = String(decoding: chunk, as: UTF8.self)
            if let line = text.split(separator: "\n").first(where: { $0.hasPrefix("id:") }) {
                primingID = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            }
            break
        }
        await transport.closeSSEStream(for: .string(requestID))

        let notification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/message",
            "params": ["level": "info", "data": "while-disconnected"] as [String: Any],
        ])
        try await transport.send(notification, options: TransportSendOptions(relatedRequestID: .string(requestID)))
        try await transport.send(makeResponseBody(id: requestID))

        let resumed = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID)
        )
        guard case .stream(let resumedStream) = resumed.body else {
            Issue.record("Expected .stream response for resume")
            return
        }
        var text = ""
        for try await chunk in resumedStream {
            text += String(decoding: chunk, as: UTF8.self)
            if text.contains(requestID) { break }
        }
        #expect(text.contains("while-disconnected"))
        await transport.disconnect()
    }

    @Test("closeSSEStream(for:) is a no-op when request has no open SSE stream")
    func testCloseSSEStreamNoOpForUnknownRequest() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "active-1"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID)
        )
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            return
        }

        // Closing an unrelated request ID leaves the active stream open.
        await transport.closeSSEStream(for: .string("unknown-request"))
        try await transport.send(makeResponseBody(id: requestID))

        var text = ""
        for try await chunk in postStream {
            text += String(decoding: chunk, as: UTF8.self)
        }
        #expect(text.contains(requestID))

        // Calling again after the stream has finished is also a no-op.
        await transport.closeSSEStream(for: .string(requestID))
        await transport.disconnect()
    }

    @Test(
        "closeSSEStream(for:) clears httpRequest(for:), ignores repeated/post-disconnect calls, and supports closing a resumed replay stream",
        .timeLimit(.minutes(2))
    )
    func testCloseSSEStreamClearsHTTPRequestAndSupportsMultipleResumptions() async throws {
        func extractEventID(from data: Data) -> String? {
            let text = String(decoding: data, as: UTF8.self)
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("id:") }) else {
                return nil
            }
            return line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        }

        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "multi-resume-1"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID)
        )
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            return
        }

        #expect(await transport.httpRequest(for: .string(requestID)) != nil)

        var postIterator = postStream.makeAsyncIterator()
        let primingChunk = try #require(try await postIterator.next())
        let primingID = try #require(extractEventID(from: primingChunk))

        await transport.closeSSEStream(for: .string(requestID))
        #expect(await transport.httpRequest(for: .string(requestID)) == nil)
        #expect(try await postIterator.next() == nil)

        // Calling a second time while the request is still open is a safe no-op.
        await transport.closeSSEStream(for: .string(requestID))

        // Buffer a notification while disconnected so resumption goes through ReplayStreamPump.
        let bufferedNotification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/message",
            "params": ["level": "info", "data": "buffered-before-first-resume"] as [String: Any],
        ])
        try await transport.send(
            bufferedNotification,
            options: TransportSendOptions(relatedRequestID: .string(requestID))
        )

        // First resumption replays the buffered notification, then transitions to the live stream.
        let firstResume = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID)
        )
        #expect(firstResume.statusCode == 200)
        guard case .stream(let firstResumeStream) = firstResume.body else {
            Issue.record("Expected .stream response for first resume")
            return
        }
        var firstResumeIterator = firstResumeStream.makeAsyncIterator()
        let replayedChunk = try #require(try await firstResumeIterator.next())
        #expect(String(decoding: replayedChunk, as: UTF8.self).contains("buffered-before-first-resume"))
        let secondPrimingChunk = try #require(try await firstResumeIterator.next())
        let secondEventID = try #require(extractEventID(from: secondPrimingChunk))

        // Closing the resumed stream detaches it cleanly without losing the in-flight request.
        await transport.closeSSEStream(for: .string(requestID))
        #expect(try await firstResumeIterator.next() == nil)

        // Buffer a second notification and final response while disconnected.
        let secondNotification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/message",
            "params": ["level": "info", "data": "buffered-before-second-resume"] as [String: Any],
        ])
        try await transport.send(
            secondNotification,
            options: TransportSendOptions(relatedRequestID: .string(requestID))
        )
        try await transport.send(makeResponseBody(id: requestID))

        // Second resumption delivers the remaining notification and the final response.
        let secondResume = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: secondEventID)
        )
        #expect(secondResume.statusCode == 200)
        guard case .stream(let secondResumeStream) = secondResume.body else {
            Issue.record("Expected .stream response for second resume")
            return
        }
        var secondText = ""
        for try await chunk in secondResumeStream {
            secondText += String(decoding: chunk, as: UTF8.self)
        }
        #expect(!secondText.contains("buffered-before-first-resume"))
        #expect(secondText.contains("buffered-before-second-resume"))
        #expect(secondText.contains("\"\(requestID)\""))

        await transport.disconnect()
        // Calling after disconnect() is also a safe no-op.
        await transport.closeSSEStream(for: .string(requestID))
    }

    @Test(
        "closeSSEStream(for:) on 2024-11-05 is a no-op before an event ID is emitted and detaches once a notification is sent",
        .timeLimit(.minutes(2))
    )
    func testCloseSSEStreamRequiresEventIDOn20241105() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport, protocolVersion: "2024-11-05")

        let requestID = "legacy-2024-11-05"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID),
                sessionID: sessionID,
                protocolVersion: "2024-11-05"
            )
        )
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        var postIterator = postStream.makeAsyncIterator()

        // Before any event ID has been sent on 2024-11-05 (no priming event), closeSSEStream is a no-op.
        #expect(await transport.httpRequest(for: .string(requestID)) != nil)
        await transport.closeSSEStream(for: .string(requestID))
        #expect(await transport.httpRequest(for: .string(requestID)) != nil)

        // Sending a notification delivers an event with an ID on the still-open stream.
        let notification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/message",
            "params": ["level": "info", "data": "first-legacy-event"] as [String: Any],
        ])
        try await transport.send(
            notification,
            options: TransportSendOptions(relatedRequestID: .string(requestID))
        )

        let notificationChunk = try #require(try await postIterator.next())
        let notificationText = String(decoding: notificationChunk, as: UTF8.self)
        #expect(notificationText.contains("first-legacy-event"))
        let idLine = try #require(
            notificationText.split(separator: "\n").first(where: { $0.hasPrefix("id:") })
        )
        let eventID = idLine.dropFirst(3).trimmingCharacters(in: .whitespaces)

        // Now that an event ID has been emitted, closeSSEStream detaches the stream cleanly.
        await transport.closeSSEStream(for: .string(requestID))
        #expect(await transport.httpRequest(for: .string(requestID)) == nil)
        #expect(try await postIterator.next() == nil)

        // Send the final response while disconnected and verify Last-Event-ID resumption delivers it.
        try await transport.send(makeResponseBody(id: requestID))
        let resumed = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: eventID, protocolVersion: "2024-11-05")
        )
        #expect(resumed.statusCode == 200)
        guard case .stream(let resumedStream) = resumed.body else {
            Issue.record("Expected .stream response for resume")
            return
        }
        var resumedText = ""
        for try await chunk in resumedStream {
            resumedText += String(decoding: chunk, as: UTF8.self)
        }
        #expect(!resumedText.contains("first-legacy-event"))
        #expect(resumedText.contains("\"\(requestID)\""))
        await transport.disconnect()
    }

    @Test("Second GET returns 409 Conflict")
    func testSecondGetReturns409() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        // First GET
        let first = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        #expect(first.statusCode == 200)

        // Second GET
        let second = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        #expect(second.statusCode == 409)

        if case .stream(let stream) = first.body {
            Task { for try await _ in stream {} }
        }
        await transport.disconnect()
    }

    // MARK: - DELETE

    @Test("DELETE terminates session")
    func testDeleteTerminatesSession() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            makeDELETERequest(sessionID: sessionID)
        )

        #expect(response.statusCode == 200)
    }

    @Test("Requests after DELETE return 404")
    func testRequestsAfterDeleteReturn404() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        // DELETE
        _ = await transport.handleRequest(makeDELETERequest(sessionID: sessionID))

        // POST after delete
        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(),
                sessionID: sessionID
            )
        )

        #expect(response.statusCode == 404)
    }

    // MARK: - Terminated State

    @Test("A terminated session returns 404 only for its own ID")
    func testTerminatedSessionStatus() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)
        await transport.disconnect()

        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: sessionID)
        )
        #expect(post.statusCode == 404)
        #expect(post.headers[HTTPHeaderName.sessionID] == sessionID)

        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        #expect(get.statusCode == 404)

        let delete = await transport.handleRequest(makeDELETERequest(sessionID: sessionID))
        #expect(delete.statusCode == 404)

        let withoutSession = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody()))
        #expect(withoutSession.statusCode == 400)
        #expect(withoutSession.headers[HTTPHeaderName.sessionID] == nil)

        let otherSession = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: "other-session"))
        #expect(otherSession.statusCode == 404)
        #expect(otherSession.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("A terminated session validates Origin and Host before session status")
    func testTerminatedSessionRejectsOriginAndHost() async throws {
        let transport = StatefulHTTPServerTransport()
        let sessionID = try await initializeSession(transport: transport)
        await transport.disconnect()

        for candidate: String? in [nil, sessionID, "other-session"] {
            let post = makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: candidate)
            var headers = post.headers
            headers[HTTPHeaderName.origin] = "https://other.example"
            let response = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: post.body))
            #expect(response.statusCode == 403)
            #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        }

        let post = makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: sessionID)
        var headers = post.headers
        headers[HTTPHeaderName.host] = "other.example"
        let response = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: headers, body: post.body))
        #expect(response.statusCode == 421)
        #expect(response.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("A terminated session validates Bearer authorization before session status")
    func testTerminatedSessionRequiresAuthorization() async throws {
        let transport = makeAuthenticatedStatefulTransport { _, _, _ in .valid(BearerTokenInfo()) }
        let sessionID = try await initializeSession(transport: transport, authorization: "Bearer valid")
        await transport.disconnect()

        for candidate in [sessionID, "other-session"] {
            let rejected = await transport.handleRequest(
                makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: candidate))
            #expect(rejected.statusCode == 401)
            #expect(rejected.headers[HTTPHeaderName.wwwAuthenticate]?.contains("Bearer ") == true)
            #expect(rejected.headers[HTTPHeaderName.sessionID] == nil)
        }

        let stale = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(), sessionID: "other-session", authorization: "Bearer valid"))
        #expect(stale.statusCode == 404)
        #expect(stale.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("A transport stopped before initialization returns 400")
    func testTerminatedBeforeInitialization() async {
        let transport = makeStatefulTransport()
        await transport.disconnect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody()))
        #expect(response.statusCode == 400)

        let withSession = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: "unknown"))
        #expect(withSession.statusCode == 400)
        #expect(withSession.headers[HTTPHeaderName.sessionID] == nil)
    }

    // MARK: - Validation While the Session Changes

    @Test("A suspending token validator is awaited before the request is handled", .timeLimit(.minutes(1)))
    func testSuspendingTokenValidator() async throws {
        let gate = ValidationGate()
        let transport = makeAuthenticatedStatefulTransport { token, _, _ in
            await gate.wait()
            return token == "valid" ? .valid(BearerTokenInfo()) : .invalidToken()
        }
        try await transport.connect()

        let finished = Flag()
        let initialize = Task {
            let response = await transport.handleRequest(
                makeStatefulPOSTRequest(body: makeInitializeBody(), authorization: "Bearer valid"))
            await finished.set()
            return response
        }
        #expect(await eventually { await gate.arrivals == 1 })

        // The transport answers other requests while the token validator suspends.
        let unauthenticated = await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody()))
        #expect(unauthenticated.statusCode == 401)
        #expect(await finished.isSet == false)

        await gate.open()
        let response = await initialize.value
        #expect(response.statusCode == 200)
        #expect(response.headers[HTTPHeaderName.sessionID] != nil)
        await transport.disconnect()
    }

    @Test("A DELETE while a POST is being validated ends the POST with 404 and opens no stream", .timeLimit(.minutes(1)))
    func testDeleteDuringPostValidation() async throws {
        let gate = ValidationGate()
        let transport = StatefulHTTPServerTransport(validators: [
            GateValidator(gate) { _, context in context.method == "POST" && !context.isInitializeRequest },
            SessionValidator(),
        ])
        let sessionID = try await initializeSession(transport: transport)

        let post = Task {
            await transport.handleRequest(makeStatefulPOSTRequest(body: makeRequestBody(id: "2"), sessionID: sessionID))
        }
        #expect(await eventually { await gate.arrivals == 1 })
        let delete = await transport.handleRequest(makeDELETERequest(sessionID: sessionID))
        #expect(delete.statusCode == 200)

        await gate.open()
        let response = await post.value
        #expect(response.statusCode == 404)
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)
        if case .stream = response.body {
            Issue.record("A POST on a terminated session opened a stream")
        }
        #expect(await transport.httpRequest(for: .string("2")) == nil)
    }

    @Test("Two initialize requests validated at the same time create one session", .timeLimit(.minutes(1)))
    func testConcurrentInitializeValidation() async throws {
        let gate = ValidationGate()
        let transport = StatefulHTTPServerTransport(validators: [
            GateValidator(gate) { _, context in context.isInitializeRequest },
            SessionValidator(),
        ])
        try await transport.connect()

        let first = Task { await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "1"))) }
        let second = Task { await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "2"))) }
        #expect(await eventually { await gate.arrivals == 2 })
        await gate.open()
        let responses = [await first.value, await second.value]

        #expect(responses.map(\.statusCode).sorted() == [200, 400])
        let created = try #require(responses.first { $0.statusCode == 200 })
        let refused = try #require(responses.first { $0.statusCode == 400 })
        #expect(created.headers[HTTPHeaderName.sessionID] != nil)
        let refusedBody = try JSONDecoder().decode(Value.self, from: try #require(refused.bodyData))
        expectWire(
            refusedBody,
            matches: [
                "jsonrpc": "2.0",
                "error": [
                    "code": .int(MCPError.Code.invalidRequest.rawValue),
                    "message": "Invalid Request: Bad Request: Session already initialized",
                ],
            ])
        await transport.disconnect()
    }

    @Test(
        "A request validated while a refused initialize drops the session gets 400 and doesn't reach the server",
        .timeLimit(.minutes(1)))
    func testRefusedInitializeDuringValidation() async throws {
        let gate = ValidationGate()
        let transport = StatefulHTTPServerTransport(validators: [
            GateValidator(gate) { _, context in context.method == "POST" && !context.isInitializeRequest },
            SessionValidator(),
        ])
        try await transport.connect()
        let initialize = await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "1")))
        let sessionID = try #require(initialize.headers[HTTPHeaderName.sessionID])

        let post = Task {
            await transport.handleRequest(makeStatefulPOSTRequest(body: makeRequestBody(id: "2"), sessionID: sessionID))
        }
        #expect(await eventually { await gate.arrivals == 1 })
        // The server refuses the initialize: the session is dropped.
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"1","error":{"code":-32603,"message":"refused"}}"#.utf8))

        await gate.open()
        let response = await post.value
        #expect(response.statusCode == 400)
        let responseBody = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        expectWire(
            responseBody,
            matches: [
                "jsonrpc": "2.0",
                "error": [
                    "code": .int(MCPError.Code.invalidRequest.rawValue),
                    "message": "Invalid Request: Bad Request: Session not initialized",
                ],
            ])

        // The server saw the initialize only.
        await transport.disconnect()
        var received: [Data] = []
        for try await message in await transport.receive() { received.append(message) }
        #expect(received.count == 1)
        #expect(received.first.map { String(decoding: $0, as: UTF8.self).contains(#""initialize""#) } == true)
    }

    @Test("A GET validated while the session terminates gets 404 and registers no stream", .timeLimit(.minutes(1)))
    func testGetDuringTermination() async throws {
        let gate = ValidationGate()
        let transport = StatefulHTTPServerTransport(validators: [GateValidator(gate, method: "GET"), SessionValidator()])
        let sessionID = try await initializeSession(transport: transport)

        let get = Task { await transport.handleRequest(makeGETRequest(sessionID: sessionID)) }
        #expect(await eventually { await gate.arrivals == 1 })
        await transport.disconnect()

        await gate.open()
        let response = await get.value
        #expect(response.statusCode == 404)
        if case .stream = response.body {
            Issue.record("A GET on a terminated session registered a stream")
        }
    }

    @Test("Concurrent DELETEs: one 200, then 404", .timeLimit(.minutes(1)))
    func testConcurrentDeletes() async throws {
        let gate = ValidationGate()
        let transport = StatefulHTTPServerTransport(validators: [GateValidator(gate, method: "DELETE"), SessionValidator()])
        let sessionID = try await initializeSession(transport: transport)

        let first = Task { await transport.handleRequest(makeDELETERequest(sessionID: sessionID)) }
        let second = Task { await transport.handleRequest(makeDELETERequest(sessionID: sessionID)) }
        #expect(await eventually { await gate.arrivals == 2 })
        await gate.open()

        #expect([await first.value.statusCode, await second.value.statusCode].sorted() == [200, 404])
    }

    @Test("A request whose session changes during every validation run gets 503", .timeLimit(.minutes(1)))
    func testSessionChangesDuringEveryValidationRun() async throws {
        let gate = ValidationGate()
        let transport = StatefulHTTPServerTransport(validators: [GateValidator(gate, method: "GET")])
        try await transport.connect()

        let get = Task { await transport.handleRequest(makeGETRequest(sessionID: "s")) }
        #expect(await eventually { await gate.arrivals == 1 })
        // The first run saw no session; an initialize creates one.
        let created = await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "1")))
        #expect(created.statusCode == 200)

        await gate.releaseOne()
        #expect(await eventually { await gate.arrivals == 2 })
        // The second run saw the session; refusing the initialize drops it.
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"1","error":{"code":-32603,"message":"refused"}}"#.utf8))

        await gate.releaseOne()
        #expect(await eventually { await gate.arrivals == 3 })
        // The third run saw no session; another initialize creates one.
        let recreated = await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "3")))
        #expect(recreated.statusCode == 200)

        await gate.releaseOne()
        let response = await get.value
        #expect(response.statusCode == 503)
        if case .stream = response.body {
            Issue.record("A GET validated against stale session state registered a stream")
        }
        #expect(await gate.arrivals == 3)
        await transport.disconnect()
    }

    // MARK: - Error Cases

    @Test("Unsupported method returns 405")
    func testUnsupportedMethodReturns405() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "PUT",
                headers: ["Mcp-Session-Id": sessionID],
                body: Data("test".utf8)
            )
        )

        #expect(response.statusCode == 405)
        await transport.disconnect()
    }

    @Test("Mutating HTTPResponse.body clears errorContext so withRequestID does not overwrite it")
    func testMutatingHTTPResponseBodyClearsErrorContext() {
        var response = HTTPResponse.error(statusCode: 400, .invalidRequest("original"))
        let custom = Data(#"{"custom":"body"}"#.utf8)
        response.body = .data(custom)
        let afterWithID = response.withRequestID(42)
        #expect(afterWithID.bodyData == custom)
    }

    @Test("Empty body returns 400")
    func testEmptyBodyReturns400() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(), sessionID: sessionID)
        )

        #expect(response.statusCode == 400)
        await transport.disconnect()
    }

    @Test("Invalid bodies return the appropriate JSON-RPC error", arguments: invalidMessageBodies)
    func testInvalidBodyErrorCode(_ body: String, _ expectedCode: Int) async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID)
        )
        await transport.disconnect()

        #expect(response.statusCode == 400)
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)
        #expect(response.headers[HTTPHeaderName.contentType] == "application/json")
        let data = try #require(response.bodyData)
        let json = try JSONDecoder().decode(Value.self, from: data)
        expectWire(json, matches: ["jsonrpc": "2.0", "id": .null, "error": ["code": .int(expectedCode)]])
    }

    @Test("Valid JSON-RPC responses are still accepted", arguments: validResponseBodies)
    func testValidResponseAccepted(_ body: String) async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)
        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID))
        await transport.disconnect()

        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)
    }

    @Test("An answer whose content the server cannot read gets 202 and reaches the server")
    func testUnreadableAnswerAccepted() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)
        let answer = Data(unreadableAnswerBody.utf8)
        let response = await transport.handleRequest(makeStatefulPOSTRequest(body: answer, sessionID: sessionID))
        await transport.disconnect()

        #expect(response.statusCode == 202)
        var received: [Data] = []
        do {
            for try await data in await transport.receive() { received.append(data) }
        } catch {}
        #expect(received == [answer])
    }

    @Test("An answer without jsonrpc 2.0 gets 400 and reaches the server only once validated")
    func testInvalidAnswerReachesServerOnceValidated() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [SessionValidator()])
        let sessionID = try await initializeSession(transport: transport)
        let answer = Data(#"{"id":"r1","result":{}}"#.utf8)

        let refused = await transport.handleRequest(makeStatefulPOSTRequest(body: answer, sessionID: "other"))
        let response = await transport.handleRequest(makeStatefulPOSTRequest(body: answer, sessionID: sessionID))
        await transport.disconnect()

        #expect(refused.statusCode == 404)
        #expect(response.statusCode == 400)
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)
        let json = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        expectWire(json, matches: ["jsonrpc": "2.0", "id": .null, "error": ["code": -32600]])
        // Only the validated POST is given to the server.
        var received: [Data] = []
        do {
            for try await data in await transport.receive() { received.append(data) }
        } catch {}
        #expect(received == [answer])
    }

    @Test("A server request answered without jsonrpc 2.0 fails instead of waiting")
    @available(*, deprecated, message: "listRoots is deprecated by SEP-2577")
    func testInvalidAnswerFailsServerRequest() async throws {
        let transport = makeStatefulTransport()
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        let roots = Task { try await server.listRoots() }
        let request = try await firstMessage(of: get) { $0.objectValue?["method"] == .string(ListRoots.name) }
        let id = try #require(request.objectValue?["id"])

        let answer = try JSONEncoder().encode(Value.object(["id": id, "result": ["roots": []]]))
        let response = await transport.handleRequest(makeStatefulPOSTRequest(body: answer, sessionID: sessionID))
        #expect(response.statusCode == 400)

        let result = await outcome(within: .seconds(5)) { try await roots.value }
        #expect(!result.didTimeOut, "listRoots never completed")
        #expect(result.mcpError == .internalError("The client sent an invalid response"))
        await server.stop()
    }

    @Test("A server request answered with a method beside the result is resolved, and the POST gets 202")
    @available(*, deprecated, message: "listRoots is deprecated by SEP-2577")
    func testAnswerWithMethodResolvesServerRequest() async throws {
        let transport = makeStatefulTransport()
        let server = Server(info: .init(name: "s", version: "1"))
        try await server.start(transport: transport)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        let roots = Task { try await server.listRoots() }
        let request = try await firstMessage(of: get) { $0.objectValue?["method"] == .string(ListRoots.name) }
        let id = try #require(request.objectValue?["id"])

        let answer = try JSONEncoder().encode(
            Value.object([
                "jsonrpc": "2.0", "id": id, "method": .string(ListRoots.name), "result": ["roots": []],
            ]))
        let response = await transport.handleRequest(makeStatefulPOSTRequest(body: answer, sessionID: sessionID))
        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)

        let result = await outcome(within: .seconds(5)) { try await roots.value }
        #expect(!result.didTimeOut, "listRoots never completed")
        #expect(result.error == nil)
        await server.stop()
    }

    @Test(
        "A request to the client withdrawn from outside its handler is cancelled on the handler's stream",
        .timeLimit(.minutes(1)))
    func testWithdrawalFollowsTheHandlersStream() async throws {
        let transport = makeStatefulTransport()
        let held = HeldElicitation()
        let server = await HeldElicitation.makeServer(holding: held)
        try await server.start(transport: transport)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        // An open GET stream: a withdrawal routed by no request goes there.
        let standalone = SSEMessages()
        await standalone.read(await transport.handleRequest(makeGETRequest(sessionID: sessionID)))
        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        await call.read(
            await transport.handleRequest(makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID)))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])
        #expect(await eventually { await held.isHeld })

        // The test task handles no client request.
        await held.cancel()
        #expect(await eventually { await call.methods.contains("result") })
        #expect(await call.methods == [CreateElicitation.name, CancelledNotification.name, "result"])
        let cancelled = await call.first(method: CancelledNotification.name)
        #expect(cancelled?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)
        #expect(await standalone.first(method: CancelledNotification.name) == nil)

        await call.stop()
        await standalone.stop()
        await server.stop()
    }

    @Test(
        "Delayed withdrawal send finishes on the handler's stream before the parent response closes it",
        .timeLimit(.minutes(1)))
    func testDelayedWithdrawalPrecedesParentResponse() async throws {
        let transport = makeStatefulTransport()
        let gated = GatedSendTransport(transport, gatingMethod: CancelledNotification.name)
        defer { Task { await gated.release() } }
        let held = HeldElicitation()
        let server = await HeldElicitation.makeServer(holding: held)
        try await server.start(transport: gated)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        let standalone = SSEMessages()
        await standalone.read(await transport.handleRequest(makeGETRequest(sessionID: sessionID)))
        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        await call.read(
            await transport.handleRequest(makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID)))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])
        #expect(await eventually { await held.isHeld })

        await held.cancel()
        try #require(await eventually { await gated.isHeld })

        // A ping completes while notifications/cancelled is held at the gate:
        // the tools/call handler must not have sent its result and closed the stream.
        let pingBody = #"{"jsonrpc":"2.0","id":"sync-ping","method":"ping"}"#
        let pingResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(pingBody.utf8), sessionID: sessionID))
        _ = try await firstMessage(of: pingResponse) { $0.objectValue?["id"] == .string("sync-ping") }
        #expect(await call.methods == [CreateElicitation.name])

        await gated.release()
        #expect(await eventually { await call.methods.contains("result") })
        #expect(await call.methods == [CreateElicitation.name, CancelledNotification.name, "result"])
        let cancelled = await call.first(method: CancelledNotification.name)
        #expect(cancelled?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)
        #expect(await standalone.first(method: CancelledNotification.name) == nil)

        await call.stop()
        await standalone.stop()
        await server.stop()
    }

    @Test(
        "In-flight withdrawal from a tool handler preserves relatedRequestID and waits for the withdrawal send before resuming",
        .timeLimit(.minutes(1)))
    func testInFlightWithdrawalPreservesRelatedRequestIDAndWaitsBeforeResuming() async throws {
        let transport = makeStatefulTransport()
        let gated = GatedSendTransport(
            transport, gatingMethods: [CreateElicitation.name, CancelledNotification.name])
        defer { Task { await gated.release() } }

        let held = HeldElicitation()
        let handlerResumed = Flag()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            let elicitation = Task {
                try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            }
            await held.hold(elicitation)
            _ = try? await elicitation.value
            await handlerResumed.set()
            return CallTool.Result(content: [])
        }
        try await server.start(transport: gated)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        let standalone = SSEMessages()
        await standalone.read(await transport.handleRequest(makeGETRequest(sessionID: sessionID)))
        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        await call.read(
            await transport.handleRequest(makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID)))

        try #require(await eventually { await gated.isHeld(method: CreateElicitation.name) })
        try #require(await eventually { await held.isHeld })

        // Cancel while the initial requestElicitation send is still in flight.
        await held.cancel()
        try #require(await eventually { await server.pendingWithdrawalCount == 1 })
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))
        #expect(await !handlerResumed.isSet)

        // Release the initial request send: the deferred withdrawal send begins and pauses at the second gate.
        await gated.release(method: CreateElicitation.name)
        try #require(await eventually { await gated.isHeld(method: CancelledNotification.name) })
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])

        // While the deferred withdrawal send is held, the handler must not resume or send its result.
        let pingBody = #"{"jsonrpc":"2.0","id":"sync-ping","method":"ping"}"#
        let pingResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(pingBody.utf8), sessionID: sessionID))
        _ = try await firstMessage(of: pingResponse) { $0.objectValue?["id"] == .string("sync-ping") }
        #expect(await !handlerResumed.isSet)
        #expect(await call.methods == [CreateElicitation.name])

        // Release the deferred withdrawal send: it carries the parent call's relatedRequestID,
        // delivers on the call's stream, and only then does the handler resume and send its result.
        await gated.release(method: CancelledNotification.name)
        #expect(await eventually { await call.methods.contains("result") })
        try #require(await eventually { await server.inFlightSendCount == 0 })
        #expect(await handlerResumed.isSet)
        #expect(await gated.options(forMethod: CancelledNotification.name)?.relatedRequestID == .string("call-1"))
        #expect(await call.methods == [CreateElicitation.name, CancelledNotification.name, "result"])
        let cancelled = await call.first(method: CancelledNotification.name)
        #expect(cancelled?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)
        #expect(await standalone.first(method: CancelledNotification.name) == nil)

        await call.stop()
        await standalone.stop()
        await server.stop()
    }

    @Test(
        "Parent-request cancellation routes the elicitation withdrawal to the standalone GET stream",
        .timeLimit(.minutes(1)))
    func testParentCancellationRoutesWithdrawalToGetStream() async throws {
        let transport = makeStatefulTransport()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let handlerCancelled = Flag()
        await server.setHandler(for: CallTool.self) { _, context in
            do {
                _ = try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            } catch is CancellationError {
                await handlerCancelled.set()
                throw CancellationError()
            }
            return CallTool.Result(content: [])
        }
        try await server.start(transport: transport)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        let standalone = SSEMessages()
        await standalone.read(await transport.handleRequest(makeGETRequest(sessionID: sessionID)))
        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        await call.read(
            await transport.handleRequest(makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID)))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])

        let cancelBody =
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"call-1","reason":"User cancelled"}}"#
        let cancelResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(cancelBody.utf8), sessionID: sessionID))
        #expect(cancelResponse.statusCode == 202)

        #expect(await eventually { await handlerCancelled.isSet })
        #expect(await eventually { await call.isFinished })
        #expect(await eventually { await standalone.first(method: CancelledNotification.name) != nil })
        #expect(await call.methods == [CreateElicitation.name])
        let withdrawal = await standalone.first(method: CancelledNotification.name)
        #expect(withdrawal?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)

        await call.stop()
        await standalone.stop()
        await server.stop()
    }

    @Test(
        "Parent-request cancellation stores the elicitation withdrawal for GET replay when no GET stream is open",
        .timeLimit(.minutes(1)))
    func testParentCancellationReplaysWithdrawalWithoutGetStream() async throws {
        let transport = makeStatefulTransport()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let handlerCancelled = Flag()
        await server.setHandler(for: CallTool.self) { _, context in
            do {
                _ = try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            } catch is CancellationError {
                await handlerCancelled.set()
                throw CancellationError()
            }
            return CallTool.Result(content: [])
        }
        try await server.start(transport: transport)

        let initialize =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{}},"clientInfo":{"name":"c","version":"1"}}}"#
        let initResponse = await transport.handleRequest(makeStatefulPOSTRequest(body: Data(initialize.utf8)))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await firstMessage(of: initResponse) { $0.objectValue?["result"] != nil }
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8), sessionID: sessionID))

        // Open a GET stream only long enough to obtain its priming event ID, then disconnect it.
        let initialGet = SSEMessages()
        await initialGet.read(await transport.handleRequest(makeGETRequest(sessionID: sessionID)))
        #expect(await eventually { await initialGet.firstEventID != nil })
        let primingID = try #require(await initialGet.firstEventID)
        await initialGet.stop()
        #expect(await eventually { await initialGet.isFinished })

        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        await call.read(
            await transport.handleRequest(makeStatefulPOSTRequest(body: Data(body.utf8), sessionID: sessionID)))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])

        let cancelBody =
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"call-1","reason":"User cancelled"}}"#
        let cancelResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(body: Data(cancelBody.utf8), sessionID: sessionID))
        #expect(cancelResponse.statusCode == 202)

        #expect(await eventually { await handlerCancelled.isSet })
        #expect(await eventually { await call.isFinished })
        #expect(await eventually { await transport.storedEventIDs.contains { $0.hasPrefix("g_") } })
        #expect(await initialGet.messages.isEmpty)
        #expect(await call.methods == [CreateElicitation.name])

        // Reconnect GET with Last-Event-ID and verify the withdrawal is replayed.
        let resumedResponse = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID))
        #expect(resumedResponse.statusCode == 200)
        let resumed = SSEMessages()
        await resumed.read(resumedResponse)
        #expect(await eventually { await resumed.first(method: CancelledNotification.name) != nil })
        let withdrawal = await resumed.first(method: CancelledNotification.name)
        #expect(withdrawal?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)

        await call.stop()
        await resumed.stop()
        await server.stop()
    }

    @Test("A request with a result or an error is accepted and reaches the server only when it reads as a response")
    func testRequestWithAnswerReachesServerAsResponseOnly() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)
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
                await transport.handleRequest(makeStatefulPOSTRequest(body: body, sessionID: sessionID)).statusCode)
        }
        await transport.disconnect()

        #expect(statuses == [202, 400, 400])
        var received: [Data] = []
        do {
            for try await data in await transport.receive() { received.append(data) }
        } catch {}
        #expect(received == [answer])
    }

    /// The first JSON-RPC message of an SSE response that matches `predicate`.
    private func firstMessage(of response: HTTPResponse, where predicate: (Value) -> Bool) async throws -> Value {
        guard case .stream(let stream) = response.body else { throw MCPError.internalError("Not an SSE response") }
        for try await chunk in stream {
            for line in String(decoding: chunk, as: UTF8.self).split(separator: "\n")
            where line.hasPrefix("data: ") {
                if let message = try? JSONDecoder().decode(Value.self, from: Data(line.dropFirst(6).utf8)),
                    predicate(message)
                {
                    return message
                }
            }
        }
        throw MCPError.internalError("The stream ended without the message")
    }

    // MARK: - OAuth Bearer Validation

    @Test("Bearer auth validator returns 401 with challenge when authorization is missing")
    func testBearerAuthValidatorMissingAuthorizationReturns401() async throws {
        let transport = makeAuthenticatedStatefulTransport(
            challengeScopes: ["files:read"]
        ) { _, _, _ in
            .valid(BearerTokenInfo())
        }
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody())
        )

        #expect(response.statusCode == 401)
        let challenge = response.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("Bearer ") == true)
        #expect(
            challenge?.contains("resource_metadata=\"\(authResourceMetadataURL.absoluteString)\"")
                == true
        )
        #expect(challenge?.contains("scope=\"files:read\"") == true)

        await transport.disconnect()
    }

    @Test("Bearer auth validator returns 401 with a challenge for another scheme")
    func testBearerAuthValidatorOtherSchemeReturns401() async throws {
        let transport = makeAuthenticatedStatefulTransport { _, _, _ in .valid(BearerTokenInfo()) }
        try await transport.connect()

        for authorization in ["Basic dGVzdA==", "Basic", ""] {
            let response = await transport.handleRequest(
                makeStatefulPOSTRequest(
                    body: makeInitializeBody(),
                    authorization: authorization
                )
            )

            // RFC 6750 §3.1: no Bearer credentials, so no error code.
            #expect(response.statusCode == 401, "\(authorization)")
            let challenge = response.headers[HTTPHeaderName.wwwAuthenticate]
            #expect(
                challenge?.contains("resource_metadata=\"\(authResourceMetadataURL.absoluteString)\"") == true)
            #expect(challenge?.contains("error=") == false)
        }

        await transport.disconnect()
    }

    @Test(
        "Bearer auth validator returns 400 with an invalid_request challenge for a malformed Bearer header",
        arguments: ["Bearer", "Bearer ", "Bearer a b", "Bearer a, Bearer b"])
    func testBearerAuthValidatorMalformedAuthorizationReturns400(_ authorization: String) async throws {
        let transport = makeAuthenticatedStatefulTransport { _, _, _ in .valid(BearerTokenInfo()) }
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeInitializeBody(),
                authorization: authorization
            )
        )

        #expect(response.statusCode == 400)
        let challenge = response.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.hasPrefix("Bearer ") == true)
        #expect(challenge?.contains("error=\"invalid_request\"") == true)
        #expect(
            challenge?.contains("resource_metadata=\"\(authResourceMetadataURL.absoluteString)\"") == true)

        await transport.disconnect()
    }

    @Test("Bearer auth validator answers .malformedRequest with an invalid_request challenge")
    func testBearerAuthValidatorMalformedRequestResultReturns400() async throws {
        let transport = makeAuthenticatedStatefulTransport { _, _, _ in
            .malformedRequest(errorDescription: "Unsupported token format")
        }
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody(), authorization: "Bearer token")
        )

        #expect(response.statusCode == 400)
        let challenge = response.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("error=\"invalid_request\"") == true)
        #expect(challenge?.contains("error_description=\"Unsupported token format\"") == true)

        await transport.disconnect()
    }

    @Test("Bearer auth validator returns 401 invalid_token for rejected token")
    func testBearerAuthValidatorInvalidTokenReturns401() async throws {
        let transport = makeAuthenticatedStatefulTransport { _, _, _ in
            .invalidToken(errorDescription: "Token expired")
        }
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeInitializeBody(),
                authorization: "Bearer expired-token"
            )
        )

        #expect(response.statusCode == 401)
        let challenge = response.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("error=\"invalid_token\"") == true)
        #expect(challenge?.contains("error_description=\"Token expired\"") == true)
        #expect(
            challenge?.contains("resource_metadata=\"\(authResourceMetadataURL.absoluteString)\"")
                == true
        )

        await transport.disconnect()
    }

    @Test("Bearer auth validator returns 403 insufficient_scope with scope challenge")
    func testBearerAuthValidatorInsufficientScopeReturns403() async throws {
        let transport = makeAuthenticatedStatefulTransport { token, _, context in
            if context.isInitializeRequest, token == "init-token" {
                return .valid(BearerTokenInfo())
            }
            if token == "read-only-token" {
                return .insufficientScope(
                    requiredScopes: ["files:read", "files:write"],
                    errorDescription: "Additional file write permission required"
                )
            }
            return .invalidToken(errorDescription: "Unknown token")
        }
        try await transport.connect()

        let initResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeInitializeBody(),
                authorization: "Bearer init-token"
            )
        )
        let sessionID = initResponse.headers[HTTPHeaderName.sessionID]
        #expect(sessionID != nil)

        guard let sessionID else {
            await transport.disconnect()
            return
        }

        let response = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeNotificationBody(),
                sessionID: sessionID,
                authorization: "Bearer read-only-token"
            )
        )

        #expect(response.statusCode == 403)
        let challenge = response.headers[HTTPHeaderName.wwwAuthenticate]
        #expect(challenge?.contains("error=\"insufficient_scope\"") == true)
        #expect(challenge?.contains("scope=\"files:read files:write\"") == true)
        #expect(
            challenge?.contains("resource_metadata=\"\(authResourceMetadataURL.absoluteString)\"")
                == true
        )
        #expect(
            challenge?.contains(
                "error_description=\"Additional file write permission required\""
            ) == true
        )

        await transport.disconnect()
    }

    // MARK: - Resumability

    @Test("GET with Last-Event-ID replays stored events")
    func testGetWithLastEventIDReplaysEvents() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        // POST a request to create events in the store
        let requestID = "resume-test"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID),
                sessionID: sessionID
            )
        )

        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream")
            return
        }

        // Collect the priming event to get its ID
        let eventIDHolder = ChunkCollector()
        let collectTask = Task {
            for try await chunk in postStream {
                await eventIDHolder.append(chunk)
                break  // Just get the first chunk (priming)
            }
        }

        // Send the response to create a stored event
        try await transport.send(makeResponseBody(id: requestID))

        try? await collectTask.value

        // Parse event ID from the collected priming event
        let collectedChunks = await eventIDHolder.getChunks()
        let primingEventID: String? = collectedChunks.first.flatMap { chunk in
            let text = String(decoding: chunk, as: UTF8.self)
            guard let range = text.range(of: "id: ") else { return nil }
            let afterID = text[range.upperBound...]
            guard let newline = afterID.firstIndex(of: "\n") else { return nil }
            return String(afterID[..<newline])
        }

        // Now try to resume with GET + Last-Event-ID
        if let eventID = primingEventID {
            let getResponse = await transport.handleRequest(
                makeGETRequest(sessionID: sessionID, lastEventID: eventID)
            )
            // Should succeed (200) and replay events
            #expect(getResponse.statusCode == 200)

            if case .stream(let stream) = getResponse.body {
                Task { for try await _ in stream {} }
            }
        }

        await transport.disconnect()
    }

    // MARK: - Stream cleanup

    /// The text of every chunk of `response`'s stream, or `nil` when the
    /// stream is still open after `timeout`.
    private func readToEnd(_ response: HTTPResponse, timeout: Duration = .seconds(30)) async -> String? {
        guard case .stream(let stream) = response.body else { return nil }
        let reader = Task { () -> String in
            var text = ""
            for try await chunk in stream { text += String(decoding: chunk, as: UTF8.self) }
            return text
        }
        let timer = Task {
            try await Task.sleep(for: timeout)
            reader.cancel()
        }
        defer { timer.cancel() }
        let text = try? await reader.value
        return reader.isCancelled ? nil : text
    }

    private func primingEventID(_ chunk: Data) -> String? {
        String(decoding: chunk, as: UTF8.self).split(separator: "\n")
            .first(where: { $0.hasPrefix("id:") })
            .map { $0.dropFirst(3).trimmingCharacters(in: .whitespaces) }
    }

    @Test("A GET stream the client disconnected can be opened again")
    func testDisconnectedGetStreamCanReopen() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let first = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let stream) = first.body else {
            Issue.record("Expected .stream response for GET")
            return
        }
        let primed = ChunkCollector()
        let reader = Task { for try await chunk in stream { await primed.append(chunk) } }
        #expect(await eventually { await !primed.getChunks().isEmpty })
        reader.cancel()

        var status = 0
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let next = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
            status = next.statusCode
            if status == 200 {
                if case .stream(let reopened) = next.body { _ = Task { for try await _ in reopened {} } }
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(status == 200)
        await transport.disconnect()
    }

    @Test("notifications/cancelled closes the request's stream and releases it")
    func testCancelledRequestIsReleased() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "cancel-1"
        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID))
        #expect(await transport.httpRequest(for: .string(requestID)) != nil)

        let cancel = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/cancelled",
            "params": ["requestId": requestID] as [String: Any],
        ])
        let accepted = await transport.handleRequest(
            makeStatefulPOSTRequest(body: cancel, sessionID: sessionID))
        #expect(accepted.statusCode == 202)

        #expect(await readToEnd(post) != nil)
        #expect(await transport.httpRequest(for: .string(requestID)) == nil)

        // Later related messages go to the GET stream.
        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let getStream) = get.body else {
            Issue.record("Expected .stream response for GET")
            return
        }
        let getTask = Task {
            var text = ""
            for try await chunk in getStream {
                text += String(decoding: chunk, as: UTF8.self)
                if text.contains("after-cancel") { break }
            }
            return text
        }
        let notification = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/message",
            "params": ["level": "info", "data": "after-cancel"] as [String: Any],
        ])
        try await transport.send(notification, options: TransportSendOptions(relatedRequestID: .string(requestID)))
        #expect(try await getTask.value.contains("after-cancel"))
        await transport.disconnect()
    }

    @Test("Resuming an answered request's stream replays it and ends")
    func testResumeOfAnsweredStreamEnds() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "answered-2"
        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID))
        guard case .stream(let postStream) = post.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        var primingID: String?
        for try await chunk in postStream {
            primingID = primingEventID(chunk)
            break
        }
        try await transport.send(makeResponseBody(id: requestID))

        let resumed = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID))
        #expect(resumed.statusCode == 200)
        let text = await readToEnd(resumed)
        #expect(text?.contains(requestID) == true)
        await transport.disconnect()
    }

    @Test("Resuming a request's stream finishes the stream it replaces", .timeLimit(.minutes(2)))
    func testResumeFinishesReplacedStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "replaced-1"
        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID))
        guard case .stream(let postStream) = post.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        var iterator = postStream.makeAsyncIterator()
        let primingID = try await iterator.next().flatMap(primingEventID)

        let resumed = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID))
        #expect(resumed.statusCode == 200)
        #expect(try await iterator.next() == nil)

        try await transport.send(makeResponseBody(id: requestID))
        #expect(await readToEnd(resumed)?.contains(requestID) == true)
        await transport.disconnect()
    }

    // MARK: - Typed request IDs

    @Test("Requests with ids 1 and \"1\" get their own streams and responses")
    func testNumberAndStringIDsAreDistinct() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        func post(id json: String) async -> HTTPResponse {
            await transport.handleRequest(
                makeStatefulPOSTRequest(
                    body: Data(#"{"jsonrpc":"2.0","id":\#(json),"method":"tools/list","params":{}}"#.utf8),
                    sessionID: sessionID))
        }
        let number = await post(id: "1")
        let string = await post(id: #""1""#)
        #expect(number.statusCode == 200)
        #expect(string.statusCode == 200)
        #expect(await transport.httpRequest(for: .number(1)) != nil)
        #expect(await transport.httpRequest(for: .string("1")) != nil)

        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"1","result":{"answer":"string"}}"#.utf8))
        #expect(await transport.httpRequest(for: .number(1)) != nil)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{"answer":"number"}}"#.utf8))

        let numberText = try #require(await readToEnd(number))
        let stringText = try #require(await readToEnd(string))
        #expect(numberText.contains(#""answer":"number""#))
        #expect(!numberText.contains(#""answer":"string""#))
        #expect(stringText.contains(#""answer":"string""#))
        #expect(!stringText.contains(#""answer":"number""#))
        await transport.disconnect()
    }

    @Test("Requests with canonically equivalent string ids get their own streams and responses")
    func testCanonicallyEquivalentIDsAreDistinct() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        func post(id json: String) async -> HTTPResponse {
            await transport.handleRequest(
                makeStatefulPOSTRequest(
                    body: Data(#"{"jsonrpc":"2.0","id":"\#(json)","method":"tools/list","params":{}}"#.utf8),
                    sessionID: sessionID))
        }
        // U+00E9, and e with U+0301: equal as Swift strings, different ids.
        let precomposed = await post(id: #"\u00e9"#)
        let decomposed = await post(id: #"e\u0301"#)
        #expect(precomposed.statusCode == 200)
        #expect(decomposed.statusCode == 200)
        #expect(await transport.httpRequest(for: .string("\u{E9}")) != nil)
        #expect(await transport.httpRequest(for: .string("e\u{301}")) != nil)

        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"e\u0301","result":{"answer":"decomposed"}}"#.utf8))
        #expect(await transport.httpRequest(for: .string("\u{E9}")) != nil)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"\u00e9","result":{"answer":"precomposed"}}"#.utf8))

        let precomposedText = try #require(await readToEnd(precomposed))
        let decomposedText = try #require(await readToEnd(decomposed))
        #expect(precomposedText.contains(#""answer":"precomposed""#))
        #expect(!precomposedText.contains(#""answer":"decomposed""#))
        #expect(decomposedText.contains(#""answer":"decomposed""#))
        #expect(!decomposedText.contains(#""answer":"precomposed""#))
        await transport.disconnect()
    }

    @Test("A request with the id _GET_stream doesn't replace the standalone stream", .timeLimit(.minutes(1)))
    func testRequestIDDoesNotTakeOverStandaloneStream() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let getStream) = get.body else {
            Issue.record("Expected .stream response for GET")
            return
        }
        let getTask = Task {
            var text = ""
            for try await chunk in getStream {
                text += String(decoding: chunk, as: UTF8.self)
                if text.contains("after-response") { break }
            }
            return text
        }

        let requestID = "_GET_stream"
        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID))
        #expect(post.statusCode == 200)

        func notify(_ marker: String) async throws {
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(marker)"}}"#.utf8))
        }
        try await notify("before-response")
        try await transport.send(makeResponseBody(id: requestID))
        try await notify("after-response")

        let getText = try await getTask.value
        #expect(getText.contains("before-response"))
        #expect(getText.contains("after-response"))
        let postText = try #require(await readToEnd(post))
        #expect(postText.contains(#""tools""#))
        #expect(!postText.contains("before-response"))
        await transport.disconnect()
    }

    @Test("Event IDs of a string request id are percent-encoded and resume")
    func testStringRequestIDEventIDsArePercentEncoded() async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "a_b\nc"
        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: requestID), sessionID: sessionID))
        guard case .stream(let postStream) = post.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        var iterator = postStream.makeAsyncIterator()
        let priming = try #require(try await iterator.next())
        // The request id's LF would end the `id:` line and start another.
        let lines = String(decoding: priming, as: UTF8.self).split(separator: "\n")
        #expect(lines.allSatisfy { $0.hasPrefix("id: ") || $0.hasPrefix("retry: ") || $0.hasPrefix("data:") })
        let primingID = try #require(primingEventID(priming))
        #expect(primingID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "%_".contains($0)) })

        await transport.closeSSEStream(for: .string(requestID))
        #expect(try await iterator.next() == nil)
        try await transport.send(makeResponseBody(id: requestID))

        // Another spelling of the same stream is not an event ID the
        // transport made.
        let respelled = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID.lowercased()))
        #expect(respelled.statusCode == 400)

        let resumed = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: primingID))
        #expect(resumed.statusCode == 200)
        #expect(await readToEnd(resumed)?.contains(#""tools""#) == true)
        await transport.disconnect()
    }

    @Test(
        "A request's stream resumes from its priming event ID",
        arguments: [ID.number(1), -1, "", "a_b\nc", "é"])
    func testRequestStreamResumes(id: ID) async throws {
        let transport = makeStatefulTransport()
        let sessionID = try await initializeSession(transport: transport)
        let idJSON = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)

        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: Data(#"{"jsonrpc":"2.0","id":\#(idJSON),"method":"tools/list","params":{}}"#.utf8),
                sessionID: sessionID))
        guard case .stream(let postStream) = post.body else {
            Issue.record("Expected .stream response for POST")
            return
        }
        var iterator = postStream.makeAsyncIterator()
        let primingID = try #require(try await iterator.next().flatMap(primingEventID))
        await transport.closeSSEStream(for: id)
        #expect(try await iterator.next() == nil)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"tools":[]}}"#.utf8))

        let resumed = await transport.handleRequest(makeGETRequest(sessionID: sessionID, lastEventID: primingID))
        #expect(resumed.statusCode == 200)
        #expect(await readToEnd(resumed)?.contains(#""tools""#) == true)
        await transport.disconnect()
    }

    @Test("retryInterval Duration writes retry milliseconds in SSE priming events")
    func testRetryIntervalDurationInPrimingEvent() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], retryInterval: .milliseconds(2500))
        let sessionID = try await initializeSession(transport: transport)

        let post = await transport.handleRequest(
            makeStatefulPOSTRequest(body: makeRequestBody(id: "retry-test"), sessionID: sessionID))
        guard case .stream(let postStream) = post.body else {
            Issue.record("Expected .stream response for POST")
            await transport.disconnect()
            return
        }
        var postIterator = postStream.makeAsyncIterator()
        let postPriming = String(decoding: try #require(try await postIterator.next()), as: UTF8.self)
        #expect(postPriming.contains("retry: 2500\n"))

        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let getStream) = get.body else {
            Issue.record("Expected .stream response for GET")
            await transport.disconnect()
            return
        }
        var getIterator = getStream.makeAsyncIterator()
        let getPriming = String(decoding: try #require(try await getIterator.next()), as: UTF8.self)
        #expect(getPriming.contains("retry: 2500\n"))

        await transport.disconnect()
    }

    @Test("The replay store keeps the newest events only")
    func testEventStoreCapacity() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [], eventStoreCapacity: 2)
        let sessionID = try await initializeSession(transport: transport)

        // No GET stream is open: each message is stored for replay. Send 4
        // so both `first` and `second` are evicted and `first` has an evicted
        // positive counter before `second`.
        let notification = makeNotificationBody(method: "notifications/tools/list_changed")
        try await transport.send(notification)
        let first = try #require(await transport.storedEventIDs.last)
        try await transport.send(notification)
        let second = try #require(await transport.storedEventIDs.last)
        try await transport.send(notification)
        try await transport.send(notification)
        let eventIDs = await transport.storedEventIDs
        #expect(eventIDs.count == 2)
        #expect(!eventIDs.contains(first))
        #expect(!eventIDs.contains(second))

        // Resuming from before a dropped event fails; from the newest dropped
        // event itself, nothing after it is lost.
        let stale = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: first))
        #expect(stale.statusCode == 400)
        let fromDropped = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: second))
        #expect(fromDropped.statusCode == 200)

        // The oldest kept event can; the newer one is replayed.
        let resumed = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: eventIDs[0]))
        #expect(resumed.statusCode == 200)
        if case .stream(let stream) = resumed.body {
            var iterator = stream.makeAsyncIterator()
            let replayed = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
            #expect(replayed.contains("id: \(eventIDs[1])"))
        }
        await transport.disconnect()
    }

    @Test("A Last-Event-ID with counter 0 is rejected")
    func testLastEventIDCounterZeroRejected() async throws {
        let transport = StatefulHTTPServerTransport(validators: [])
        let sessionID = try await initializeSession(transport: transport)

        // Counters issued by the transport start at 1: g_0 is never valid,
        // even on a fresh session or after events are stored.
        let fresh = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: "g_0"))
        #expect(fresh.statusCode == 400)

        let notification = makeNotificationBody(method: "notifications/tools/list_changed")
        try await transport.send(notification)
        let withStored = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: "g_0"))
        #expect(withStored.statusCode == 400)

        // Open a standalone GET stream; g_0 must not replace it.
        let standalone = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        #expect(standalone.statusCode == 200)
        let replaceAttempt = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: "g_0"))
        #expect(replaceAttempt.statusCode == 400)
        await transport.disconnect()
    }

    @Test(
        "StatefulHTTPServerTransport deinit finishes receive(), request SSE, and standalone GET streams",
        .timeLimit(.minutes(2)))
    func testStatefulDeinitFinishesStreams() async throws {
        let weakTransport = Locked(WeakBox<StatefulHTTPServerTransport>())
        let incoming: AsyncThrowingStream<Data, Swift.Error>
        let requestSSE: AsyncThrowingStream<Data, Swift.Error>
        let standaloneSSE: AsyncThrowingStream<Data, Swift.Error>

        do {
            let transport = makeStatefulTransport()
            weakTransport.withLock { $0.value = transport }
            try await transport.connect()
            incoming = await transport.receive()

            let initResponse = await transport.handleRequest(
                makeStatefulPOSTRequest(body: makeInitializeBody())
            )
            guard case .stream(let reqStream) = initResponse.body else {
                Issue.record("Expected SSE stream for initialize")
                return
            }
            requestSSE = reqStream
            let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])

            let getResponse = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
            guard case .stream(let getStream) = getResponse.body else {
                Issue.record("Expected standalone GET SSE stream, got \(getResponse.statusCode)")
                return
            }
            standaloneSSE = getStream
        }

        // Transport dropped without disconnect(): all streams must finish cleanly.
        #expect(await eventually { weakTransport.withLock { $0.value == nil } })

        let incomingResult = await outcome(within: .seconds(30)) {
            for try await _ in incoming {}
        }
        #expect(!incomingResult.didTimeOut)
        #expect(incomingResult.error == nil)

        let reqResult = await outcome(within: .seconds(30)) {
            for try await _ in requestSSE {}
        }
        #expect(!reqResult.didTimeOut)
        #expect(reqResult.error == nil)

        let getResult = await outcome(within: .seconds(30)) {
            for try await _ in standaloneSSE {}
        }
        #expect(!getResult.didTimeOut)
        #expect(getResult.error == nil)
    }
}

// MARK: - StatelessHTTPServerTransport Tests

@Suite("StatelessHTTPServerTransport Tests")
struct StatelessHTTPServerTransportTests {

    @Test(
        "A request to the client withdrawn from outside its handler is cancelled on the handler's stream",
        .timeLimit(.minutes(1)))
    func testWithdrawalFollowsTheHandlersStream() async throws {
        let transport = makeStatelessTransport()
        let held = HeldElicitation()
        let server = await HeldElicitation.makeServer(holding: held)
        try await server.start(transport: transport)

        // A handshake tools/call, served without a session.
        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        let request = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
            body: Data(body.utf8))
        await call.read(await transport.handleRequest(request))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])
        #expect(await eventually { await held.isHeld })

        // The test task handles no client request: without the request's own
        // route, the transport drops the withdrawal.
        await held.cancel()
        #expect(await eventually { await call.methods.contains("result") })
        #expect(await call.methods == [CreateElicitation.name, CancelledNotification.name, "result"])
        let cancelled = await call.first(method: CancelledNotification.name)
        #expect(cancelled?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)

        await call.stop()
        await server.stop()
    }

    @Test(
        "Delayed withdrawal send finishes on the handler's stream before the parent response closes it",
        .timeLimit(.minutes(1)))
    func testDelayedWithdrawalPrecedesParentResponse() async throws {
        let transport = makeStatelessTransport()
        let gated = GatedSendTransport(transport, gatingMethod: CancelledNotification.name)
        defer { Task { await gated.release() } }
        let held = HeldElicitation()
        let server = await HeldElicitation.makeServer(holding: held)
        try await server.start(transport: gated)

        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        let request = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
            body: Data(body.utf8))
        await call.read(await transport.handleRequest(request))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })
        let elicitationID = try #require(await call.first(method: CreateElicitation.name)?.objectValue?["id"])
        #expect(await eventually { await held.isHeld })

        await held.cancel()
        try #require(await eventually { await gated.isHeld })

        // A ping completes while notifications/cancelled is held at the gate:
        // the tools/call handler must not have sent its result and closed the exchange.
        let pingRequest = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"],
            body: Data(#"{"jsonrpc":"2.0","id":"sync-ping","method":"ping"}"#.utf8))
        let pingResponse = await transport.handleRequest(pingRequest)
        #expect(pingResponse.statusCode == 200)
        #expect(await call.methods == [CreateElicitation.name])

        await gated.release()
        #expect(await eventually { await call.methods.contains("result") })
        #expect(await call.methods == [CreateElicitation.name, CancelledNotification.name, "result"])
        let cancelled = await call.first(method: CancelledNotification.name)
        #expect(cancelled?.objectValue?["params"]?.objectValue?["requestId"] == elicitationID)

        await call.stop()
        await server.stop()
    }

    @Test(
        "Parent-request cancellation cancels the handler with CancellationError and drops the withdrawal cleanly",
        .timeLimit(.minutes(1)))
    func testParentCancellationCancelsHandlerAndDropsWithdrawal() async throws {
        let transport = makeStatelessTransport()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let handlerCancelled = Flag()
        await server.setHandler(for: CallTool.self) { _, context in
            do {
                _ = try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            } catch is CancellationError {
                await handlerCancelled.set()
                throw CancellationError()
            }
            return CallTool.Result(content: [])
        }
        try await server.start(transport: transport)

        let headers = [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "Authorization": "Bearer test-token",
        ]
        let call = SSEMessages()
        let body = #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"confirm"}}"#
        await call.read(await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8))))
        #expect(await eventually { await call.first(method: CreateElicitation.name) != nil })

        let cancelBody =
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"call-1","reason":"User cancelled"}}"#
        let cancelResponse = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: headers, body: Data(cancelBody.utf8)))
        #expect(cancelResponse.statusCode == 202)

        #expect(await eventually { await handlerCancelled.isSet })
        #expect(await eventually { await call.isFinished })
        #expect(await call.methods == [CreateElicitation.name])

        // The transport and server remain healthy after dropping the withdrawal.
        let pingResponse = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: headers, body: Data(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#.utf8)))
        #expect(pingResponse.statusCode == 200)

        await call.stop()
        await server.stop()
    }

    // MARK: - Lifecycle

    @Test("Connect succeeds")
    func testConnectSucceeds() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        await transport.disconnect()
    }

    @Test("Double connect throws alreadyConnected")
    func testDoubleConnectThrows() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        await #expect(throws: MCPError.alreadyConnected) {
            try await transport.connect()
        }
        await transport.disconnect()
    }

    @Test("Send after disconnect throws connectionClosed")
    func testSendAfterDisconnectThrows() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        await transport.disconnect()
        do {
            try await transport.send(Data("test".utf8))
            Issue.record("Expected connectionClosed error")
        } catch let error as MCPError {
            #expect(error == .connectionClosed)
        }
    }

    // MARK: - POST Request/Response

    @Test("Request waits for response then returns JSON")
    func testRequestWaitsForResponse() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let requestBody = makeRequestBody(id: "42", method: "tools/list")
        let responseBody = makeResponseBody(id: "42")

        // handleRequest blocks waiting for response
        let handleTask = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(body: requestBody)
            )
        }

        // The server sees the request under an internal id; answer with it.
        let internalID = try await nextServerRequestID(transport)
        #expect(internalID != "42")
        try await transport.send(makeResponseBody(id: internalID))

        let httpResponse = await handleTask.value
        #expect(httpResponse.statusCode == 200)
        let body = try JSONSerialization.jsonObject(with: #require(httpResponse.bodyData)) as? [String: Any]
        #expect(body?["id"] as? String == "42")
        #expect(httpResponse.headers[HTTPHeaderName.contentType] == ContentType.json)
        _ = responseBody

        await transport.disconnect()
    }

    @Test("Notification returns 202 Accepted")
    func testNotificationReturns202() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatelessPOSTRequest(body: makeNotificationBody())
        )

        #expect(response.statusCode == 202)
        await transport.disconnect()
    }

    @Test("Notification yields to receive stream")
    func testNotificationYieldsToReceive() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let notificationBody = makeNotificationBody(method: "notifications/test")

        // Start receiving
        let receiveTask = Task {
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }

        _ = await transport.handleRequest(
            makeStatelessPOSTRequest(body: notificationBody)
        )

        let received = try await receiveTask.value
        #expect(received == notificationBody)

        await transport.disconnect()
    }

    // MARK: - Unsupported Methods

    @Test("GET returns 405 Method Not Allowed")
    func testGetReturns405() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: ["Accept": "text/event-stream"])
        )

        #expect(response.statusCode == 405)
        await transport.disconnect()
    }

    @Test("DELETE returns 405 Method Not Allowed")
    func testDeleteReturns405() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            HTTPRequest(method: "DELETE")
        )

        #expect(response.statusCode == 405)
        await transport.disconnect()
    }

    // MARK: - Error Cases

    @Test("Empty body returns 400")
    func testEmptyBodyReturns400() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            makeStatelessPOSTRequest(body: Data())
        )

        #expect(response.statusCode == 400)
        await transport.disconnect()
    }

    @Test(
        "Invalid bodies return the appropriate JSON-RPC error in both protocol eras",
        arguments: invalidMessageBodies, [Version.v2025_11_25, Version.v2026_07_28]
    )
    func testInvalidBodyErrorCode(_ invalid: (String, Int), protocolVersion: String) async throws {
        let (body, expectedCode) = invalid
        let transport = makeStatelessTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.contentType: "application/json",
                    HTTPHeaderName.accept: "application/json",
                    HTTPHeaderName.protocolVersion: protocolVersion,
                ],
                body: Data(body.utf8))
        )
        await transport.disconnect()

        #expect(response.statusCode == 400)
        #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        #expect(response.headers[HTTPHeaderName.contentType] == "application/json")
        let data = try #require(response.bodyData)
        let json = try JSONDecoder().decode(Value.self, from: data)
        expectWire(json, matches: ["jsonrpc": "2.0", "id": .null, "error": ["code": .int(expectedCode)]])
    }

    @Test("Valid JSON-RPC responses are still accepted", arguments: validResponseBodies)
    func testValidResponseAccepted(_ body: String) async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        let response = await transport.handleRequest(
            makeStatelessPOSTRequest(body: Data(body.utf8)))
        await transport.disconnect()

        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)
    }

    @Test("An answer whose content the server cannot read gets 202 and reaches the server")
    func testUnreadableAnswerAccepted() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        let answer = Data(unreadableAnswerBody.utf8)
        let response = await transport.handleRequest(makeStatelessPOSTRequest(body: answer))
        await transport.disconnect()

        #expect(response.statusCode == 202)
        var received: [Data] = []
        do {
            for try await data in await transport.receive() { received.append(data) }
        } catch {}
        #expect(received == [answer])
    }

    @Test("An answer without jsonrpc 2.0 gets 400 and is given to the server")
    func testInvalidAnswerReachesServer() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        let answer = Data(#"{"jsonrpc":"1.0","id":"r1","error":{"code":-32603,"message":"x"}}"#.utf8)
        let response = await transport.handleRequest(makeStatelessPOSTRequest(body: answer))
        await transport.disconnect()

        #expect(response.statusCode == 400)
        let json = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        expectWire(json, matches: ["jsonrpc": "2.0", "id": .null, "error": ["code": -32600]])
        var received: [Data] = []
        do {
            for try await data in await transport.receive() { received.append(data) }
        } catch {}
        #expect(received == [answer])
    }

    // MARK: - Terminated State

    @Test("After disconnect returns 404")
    func testAfterDisconnectReturns404() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        await transport.disconnect()

        let response = await transport.handleRequest(
            makeStatelessPOSTRequest(body: makeRequestBody())
        )

        #expect(response.statusCode == 404)
    }

    @Test("Disconnect cancels waiting requests")
    func testDisconnectCancelsWaitingRequests() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let requestBody = makeRequestBody(id: "cancel-test")

        // Start a request that will block
        let handleTask = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(body: requestBody)
            )
        }

        _ = try await nextServerRequestID(transport)

        // Disconnect while request is pending
        await transport.disconnect()

        let response = await handleTask.value
        // The server never answered: 503 Service Unavailable.
        #expect(response.statusCode == 503)
    }

    @Test("A client that goes away before a JSON reply cancels the request")
    func testCancelledJSONExchangeCancelsRequest() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        let received = Counter()
        let incoming = Task { () -> [String] in
            var methods: [String] = []
            for try await data in await transport.receive() {
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                methods.append(json?["method"] as? String ?? "")
                await received.increment()
                if methods.count == 2 { break }
            }
            return methods
        }
        let handleTask = Task {
            await transport.handleRequest(makeStatelessPOSTRequest(body: makeRequestBody(id: "gone")))
        }
        #expect(await eventually { await received.value >= 1 })
        handleTask.cancel()

        // The server sees the request, then its cancellation.
        #expect(try await incoming.value == ["tools/list", "notifications/cancelled"])
        #expect(await handleTask.value.statusCode == 503)
        await transport.disconnect()
    }

    @Test("StatelessHTTPServerTransport normalizes non-positive keepAliveInterval to nil", .timeLimit(.minutes(2)))
    func testStatelessKeepAliveIntervalNormalization() async {
        #expect(await StatelessHTTPServerTransport(keepAliveInterval: .zero).keepAliveInterval == nil)
        #expect(await StatelessHTTPServerTransport(keepAliveInterval: .seconds(-1)).keepAliveInterval == nil)
        #expect(await StatelessHTTPServerTransport(keepAliveInterval: .nanoseconds(-1)).keepAliveInterval == nil)
        #expect(await StatelessHTTPServerTransport(keepAliveInterval: nil).keepAliveInterval == nil)
        #expect(
            await StatelessHTTPServerTransport(keepAliveInterval: .milliseconds(50)).keepAliveInterval
                == .milliseconds(50))
    }

    @Test("Zero keepAliveInterval does not spin or evict SSE notifications", .timeLimit(.minutes(2)))
    func testZeroKeepAliveDoesNotFloodOrEvict() async throws {
        let transport = StatelessHTTPServerTransport(
            validators: [],
            keepAliveInterval: .zero
        )
        try await transport.connect()
        do {
            let requestBody = makeRequestBody(id: "req-1", method: "tools/call")
            let responseTask = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: requestBody,
                        accept: "\(ContentType.json), \(ContentType.sse)")
                )
            }

            // Read the rewritten request to obtain its internal ID.
            let internalID = try await nextServerRequestID(transport)

            // Send a notification to open the SSE stream.
            let notification = Data(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p1","progress":1}}"#
                    .utf8)
            try await transport.send(notification, options: .init(relatedRequestID: .string(internalID)))

            let httpResponse = await responseTask.value
            guard case .stream(let sseStream) = httpResponse.body else {
                await transport.disconnect()
                Issue.record("Expected SSE stream, got status \(httpResponse.statusCode)")
                return
            }

            // Send the final response and verify only our notification and response arrive
            // (no keep-alive comments flooding or evicting real messages).
            let finalResponse = Data(
                #"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"ok":true}}"#.utf8)
            try await transport.send(finalResponse, options: .init())

            var chunks: [String] = []
            for try await chunk in sseStream {
                chunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(chunks.count == 2)
            #expect(chunks[0].contains("notifications/progress"))
            #expect(chunks[1].contains("\"ok\":true"))
            #expect(!chunks.contains { $0.contains("keep-alive") })
        } catch {
            await transport.disconnect()
            throw error
        }

        await transport.disconnect()
    }

    @Test("HTTP server transports reject MCP requests with 503 before connect()", .timeLimit(.minutes(2)))
    func testHandleRequestBeforeConnectReturns503() async throws {
        func expectNotConnected503(_ response: HTTPResponse, id: Value) throws {
            #expect(response.statusCode == 503)
            let data = try #require(response.bodyData)
            let json = try JSONDecoder().decode(Value.self, from: data)
            expectWire(
                json,
                matches: [
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": ["code": .int(MCPError.notConnected.code.rawValue)],
                ])
        }

        let stateless = StatelessHTTPServerTransport(validators: [])
        let statelessPost = await stateless.handleRequest(
            makeStatelessPOSTRequest(body: makeRequestBody(id: "s1", method: "ping")))
        try expectNotConnected503(statelessPost, id: "s1")

        let stateful = StatefulHTTPServerTransport(validators: [])
        let statefulInit = await stateful.handleRequest(
            makeStatefulPOSTRequest(body: makeInitializeBody(id: "i1")))
        try expectNotConnected503(statefulInit, id: "i1")
        #expect(statefulInit.headers[HTTPHeaderName.sessionID] == nil)

        let statefulStatelessPost = await stateful.handleRequest(
            makeStatelessPOSTRequest(body: makeRequestBody(id: "u1", method: "ping")))
        try expectNotConnected503(statefulStatelessPost, id: "u1")

        let statefulGet = await stateful.handleRequest(makeGETRequest(sessionID: "any"))
        try expectNotConnected503(statefulGet, id: .null)

        let statefulDelete = await stateful.handleRequest(makeDELETERequest(sessionID: "any"))
        try expectNotConnected503(statefulDelete, id: .null)

        // Neither transport queued messages on its receive stream before connect().
        await stateless.disconnect()
        await stateful.disconnect()
        var received: [Data] = []
        for try await data in await stateless.receive() { received.append(data) }
        for try await data in await stateful.receive() { received.append(data) }
        #expect(received.isEmpty)
    }

    @Test("A validator's refusal wins over the 503 before connect(), and the transport serves after connect()", .timeLimit(.minutes(2)))
    func testPreConnectValidatorPrecedenceAndRecovery() async throws {
        // With the default validators a POST without a JSON Content-Type is refused (415) before connect().
        let transport = StatefulHTTPServerTransport()
        let refused = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: ["Content-Type": "text/plain", "Accept": "application/json, text/event-stream"],
                body: makeInitializeBody(id: "i1")))
        #expect(refused.statusCode == 415)

        let stateless = StatelessHTTPServerTransport()
        let statelessRefused = await stateless.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: ["Content-Type": "text/plain", "Accept": "application/json"],
                body: makeRequestBody(id: "s1", method: "ping")))
        #expect(statelessRefused.statusCode == 415)

        // A request that passes the validators is turned away with 503 until connect(), then served.
        let open = StatefulHTTPServerTransport(validators: [])
        let early = await open.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "i2")))
        #expect(early.statusCode == 503)
        let sessionID = try await initializeSession(transport: open)
        #expect(!sessionID.isEmpty)
        await open.disconnect()
    }

    @Test("Pre-connect initialize returns 503 without invoking sessionPrincipal", .timeLimit(.minutes(2)))
    func testPreConnectInitializeSkipsSessionPrincipal() async throws {
        let principalCalls = Locked(0)
        let transport = StatefulHTTPServerTransport(
            validators: [],
            sessionPrincipal: { _ in
                principalCalls.withLock { $0 += 1 }
                return "alice"
            })
        let early = await transport.handleRequest(makeStatefulPOSTRequest(body: makeInitializeBody(id: "i1")))
        #expect(early.statusCode == 503)
        #expect(principalCalls.withLock { $0 } == 0)

        let sessionID = try await initializeSession(transport: transport)
        #expect(!sessionID.isEmpty)
        #expect(principalCalls.withLock { $0 } == 1)
        await transport.disconnect()
    }

    @Test("StatefulHTTPServerTransport normalizes non-positive keepAliveInterval to nil", .timeLimit(.minutes(2)))
    func testStatefulKeepAliveIntervalNormalization() async {
        #expect(await StatefulHTTPServerTransport().keepAliveInterval == .seconds(15))
        #expect(await StatefulHTTPServerTransport(keepAliveInterval: .zero).keepAliveInterval == nil)
        #expect(await StatefulHTTPServerTransport(keepAliveInterval: .seconds(-1)).keepAliveInterval == nil)
        #expect(
            await StatefulHTTPServerTransport(keepAliveInterval: .milliseconds(50)).keepAliveInterval
                == .milliseconds(50))
    }

    @Test("StatefulHTTPServerTransport sends keep-alive comments on idle standalone and POST streams", .timeLimit(.minutes(2)))
    func testStatefulKeepAliveOnIdleStream() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(25))
        let sessionID = try await initializeSession(transport: transport)

        let getResponse = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let getSSE) = getResponse.body else {
            Issue.record("Expected GET SSE stream")
            await transport.disconnect()
            return
        }

        let getResult = await outcome(within: .seconds(30)) {
            for try await chunk in getSSE where String(decoding: chunk, as: UTF8.self).contains(": keep-alive") {
                return true
            }
            return false
        }
        guard case .returned(let sawGetKeepAlive) = getResult else {
            await transport.disconnect()
            Issue.record("No keep-alive comment arrived on GET stream: \(getResult)")
            return
        }
        #expect(sawGetKeepAlive)

        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: "req-ka", method: "tools/call"),
                sessionID: sessionID
            ))
        guard case .stream(let postSSE) = postResponse.body else {
            Issue.record("Expected POST SSE stream")
            await transport.disconnect()
            return
        }

        let postResult = await outcome(within: .seconds(30)) {
            var sawKeepAlive = false
            var sawResponse = false
            for try await chunk in postSSE {
                let text = String(decoding: chunk, as: UTF8.self)
                if !sawKeepAlive, text.contains(": keep-alive") {
                    sawKeepAlive = true
                    try await transport.send(makeResponseBody(id: "req-ka"))
                } else if text.contains("\"req-ka\"") {
                    sawResponse = true
                }
            }
            return (sawKeepAlive, sawResponse)
        }
        await transport.disconnect()

        guard case .returned(let (sawPostKeepAlive, sawPostResponse)) = postResult else {
            Issue.record("POST stream did not complete cleanly after keep-alive: \(postResult)")
            return
        }
        #expect(sawPostKeepAlive)
        #expect(sawPostResponse)
    }

    @Test(
        "Standalone and resumed GET streams unregister and can reopen after keep-alive comments fire",
        .timeLimit(.minutes(2)))
    func testStatefulGetStreamReopensAfterKeepAlive() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(25))
        let sessionID = try await initializeSession(transport: transport)

        // 1. Standalone GET stream: cancel reader after receiving a keep-alive comment.
        let firstGet = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        #expect(firstGet.statusCode == 200)
        guard case .stream(let firstStream) = firstGet.body else {
            Issue.record("Expected first standalone GET SSE stream")
            await transport.disconnect()
            return
        }
        let firstSawKeepAlive = Locked(false)
        let firstReader = Task {
            for try await chunk in firstStream {
                if String(decoding: chunk, as: UTF8.self).contains(": keep-alive") {
                    firstSawKeepAlive.withLock { $0 = true }
                }
            }
        }
        #expect(await eventually { firstSawKeepAlive.withLock { $0 } })
        firstReader.cancel()
        _ = try? await firstReader.value

        // A subsequent non-resumed GET must succeed with 200 rather than staying wedged at 409.
        let reopened = Locked<AsyncThrowingStream<Data, Swift.Error>?>(nil)
        let didReopenAfterStandalone = await eventually {
            let response = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
            guard response.statusCode == 200, case .stream(let stream) = response.body else {
                return false
            }
            reopened.withLock { $0 = stream }
            return true
        }
        #expect(didReopenAfterStandalone)

        // Send two standalone notifications to record replayable standalone event IDs, then drop the stream.
        try await transport.send(makeNotificationBody(method: "test_notice_1"))
        let resumeFromID = try #require(await transport.storedEventIDs.last)
        try await transport.send(makeNotificationBody(method: "test_notice_2"))
        reopened.withLock { $0 = nil }

        // 2. Resumed Last-Event-ID GET stream (replaying stored events, then live keep-alives):
        // cancel reader after both a replayed event and a keep-alive arrive.
        let resumedGet = await transport.handleRequest(
            makeGETRequest(sessionID: sessionID, lastEventID: resumeFromID))
        #expect(resumedGet.statusCode == 200)
        guard case .stream(let resumedStream) = resumedGet.body else {
            Issue.record("Expected resumed GET SSE stream")
            await transport.disconnect()
            return
        }
        let resumedState = Locked((sawReplayed: false, sawKeepAlive: false))
        let resumedReader = Task {
            for try await chunk in resumedStream {
                let text = String(decoding: chunk, as: UTF8.self)
                if text.contains("test_notice_2") {
                    resumedState.withLock { $0.sawReplayed = true }
                } else if text.contains(": keep-alive") {
                    resumedState.withLock { $0.sawKeepAlive = true }
                }
            }
        }
        #expect(await eventually {
            let s = resumedState.withLock { $0 }
            return s.sawReplayed && s.sawKeepAlive
        })
        resumedReader.cancel()
        _ = try? await resumedReader.value

        // Reopen a fresh non-resumed GET after the resumed stream disconnects post-keep-alive.
        let didReopenAfterResume = await eventually {
            let response = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
            return response.statusCode == 200
        }
        #expect(didReopenAfterResume)
        await transport.disconnect()
    }

    @Test("A keep-alive comment carries no event ID and is not stored for replay", .timeLimit(.minutes(2)))
    func testStatefulKeepAliveIsNotStored() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(25))
        let sessionID = try await initializeSession(transport: transport)
        let storedBefore = await transport.storedEventIDs

        let response = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let sse) = response.body else {
            Issue.record("Expected SSE stream")
            await transport.disconnect()
            return
        }
        let result = await outcome(within: .seconds(30)) {
            for try await chunk in sse where String(decoding: chunk, as: UTF8.self).contains("keep-alive") {
                return String(decoding: chunk, as: UTF8.self)
            }
            return ""
        }
        let storedAfter = await transport.storedEventIDs
        await transport.disconnect()

        guard case .returned(let comment) = result else {
            Issue.record("No keep-alive comment arrived: \(result)")
            return
        }
        #expect(comment == ": keep-alive\n\n")
        #expect(storedAfter == storedBefore)
    }

    @Test("A paused consumer does not lose its POST response to keep-alives", .timeLimit(.minutes(2)))
    func testStatefulKeepAliveDoesNotFillBufferForPausedConsumer() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: .milliseconds(1),
            eventStoreCapacity: StatefulHTTPServerTransport.maximumBufferedSSEEvents + 16
        )
        let sessionID = try await initializeSession(transport: transport)

        // 2024-11-05 sends no priming event, so every slot of the bounded SSE queue is free.
        let requestID = "paused-ka"
        let postResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: "2024-11-05",
                ],
                body: makeRequestBody(id: requestID, method: "tools/call")
            ))
        guard case .stream(let postSSE) = postResponse.body else {
            Issue.record("Expected POST SSE stream")
            await transport.disconnect()
            return
        }

        // Pause before reading while filling the entire bounded queue with real events + final response.
        try await Task.sleep(for: .milliseconds(30))
        let notificationCount = StatefulHTTPServerTransport.maximumBufferedSSEEvents - 1
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#.utf8)
        for _ in 0..<notificationCount {
            try await transport.send(
                notification, options: TransportSendOptions(relatedRequestID: .string(requestID)))
        }
        try await transport.send(makeResponseBody(id: requestID))

        let result = await outcome(within: .seconds(30)) {
            var notifications = 0
            var sawResponse = false
            for try await chunk in postSSE {
                let text = String(decoding: chunk, as: UTF8.self)
                if text.contains("notifications/progress") {
                    notifications += 1
                } else if text.contains("\"\(requestID)\"") {
                    sawResponse = true
                }
            }
            return (notifications, sawResponse)
        }
        await transport.disconnect()

        // Every real event arriving proves no keep-alive took a slot of the full queue while the
        // consumer paused: one would have made the final response drop and detach the stream.
        guard case .returned(let (notifications, sawResponse)) = result else {
            Issue.record("Paused POST stream did not finish cleanly: \(result)")
            return
        }
        #expect(notifications == notificationCount)
        #expect(sawResponse)
    }

    @Test("A resumed Last-Event-ID stream delivers replayed events, keep-alives, and live events", .timeLimit(.minutes(2)))
    func testStatefulKeepAliveOnResumedStream() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(25))
        let sessionID = try await initializeSession(transport: transport)

        let requestID = "resume-ka"
        let postResponse = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: makeRequestBody(id: requestID, method: "tools/call"),
                sessionID: sessionID
            ))
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected POST SSE stream")
            await transport.disconnect()
            return
        }
        var primingID: String?
        for try await chunk in postStream {
            let text = String(decoding: chunk, as: UTF8.self)
            if let line = text.split(separator: "\n").first(where: { $0.hasPrefix("id:") }) {
                primingID = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let resumeID = try #require(primingID)
        await transport.closeSSEStream(for: .string(requestID))

        let replayedNotification = Data(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"replayed-before-ka"}}"#
                .utf8)
        try await transport.send(
            replayedNotification, options: TransportSendOptions(relatedRequestID: .string(requestID)))
        let resumed = await transport.handleRequest(makeGETRequest(sessionID: sessionID, lastEventID: resumeID))
        guard case .stream(let resumedSSE) = resumed.body else {
            Issue.record("Expected resumed SSE stream")
            await transport.disconnect()
            return
        }
        let storedAtResume = await transport.storedEventIDs

        let result = await outcome(within: .seconds(30)) {
            var sawReplay = false
            var sawKeepAlive = false
            var sawLiveResponse = false
            var storedWhenKeepAliveArrived: [String]?
            for try await chunk in resumedSSE {
                let text = String(decoding: chunk, as: UTF8.self)
                if text.contains("replayed-before-ka") {
                    sawReplay = true
                } else if !sawKeepAlive, text.contains(": keep-alive") {
                    sawKeepAlive = true
                    storedWhenKeepAliveArrived = await transport.storedEventIDs
                    try await transport.send(makeResponseBody(id: requestID))
                } else if text.contains("\"\(requestID)\"") {
                    sawLiveResponse = true
                }
            }
            return (sawReplay, sawKeepAlive, sawLiveResponse, storedWhenKeepAliveArrived)
        }
        await transport.disconnect()

        guard case .returned(let (sawReplay, sawKeepAlive, sawLiveResponse, storedWhenKeepAliveArrived)) = result else {
            Issue.record("Resumed stream did not complete cleanly: \(result)")
            return
        }
        #expect(sawReplay)
        #expect(sawKeepAlive)
        #expect(sawLiveResponse)
        #expect(storedWhenKeepAliveArrived == storedAtResume)
    }

    @Test(
        "StatefulHTTPServerTransport deinit finishes streams without retaining self when keepAliveInterval is set",
        .timeLimit(.minutes(2)))
    func testStatefulDeinitWithKeepAlive() async throws {
        let weakTransport = Locked(WeakBox<StatefulHTTPServerTransport>())
        let incoming: AsyncThrowingStream<Data, Swift.Error>
        let sawKeepAlive = Locked(false)
        let readerTask: Task<Void, Swift.Error>

        do {
            let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(25))
            weakTransport.withLock { $0.value = transport }
            try await transport.connect()
            incoming = await transport.receive()

            let initResponse = await transport.handleRequest(
                makeStatefulPOSTRequest(body: makeInitializeBody()))
            let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
            let getResponse = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
            guard case .stream(let getStream) = getResponse.body else {
                Issue.record("Expected standalone GET SSE stream")
                return
            }
            // Start iterating before transport leaves scope so the keep-alive heartbeat is active.
            readerTask = Task {
                for try await chunk in getStream {
                    if String(decoding: chunk, as: UTF8.self).contains(": keep-alive") {
                        sawKeepAlive.withLock { $0 = true }
                    }
                }
            }
            #expect(await eventually { sawKeepAlive.withLock { $0 } })
        }

        // Transport dropped without disconnect(): active off-actor heartbeat must not retain self.
        #expect(await eventually { weakTransport.withLock { $0.value == nil } })

        let incomingResult = await outcome(within: .seconds(30)) {
            for try await _ in incoming {}
        }
        #expect(!incomingResult.didTimeOut)
        #expect(incomingResult.error == nil)

        let getResult = await outcome(within: .seconds(30)) {
            try await readerTask.value
        }
        #expect(!getResult.didTimeOut)
        #expect(getResult.error == nil)
    }

    @Test(
        "StatelessHTTPServerTransport deinit finishes receive() and open SSE streams without retaining self",
        .timeLimit(.minutes(2)))
    func testStatelessDeinitFinishesStreams() async throws {
        let weakTransport = Locked(WeakBox<StatelessHTTPServerTransport>())
        let incoming: AsyncThrowingStream<Data, Swift.Error>
        let sseStream: AsyncThrowingStream<Data, Swift.Error>

        do {
            let transport = StatelessHTTPServerTransport(
                validators: [],
                keepAliveInterval: .milliseconds(25)
            )
            weakTransport.withLock { $0.value = transport }
            try await transport.connect()
            incoming = await transport.receive()

            let responseTask = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: makeRequestBody(id: "1", method: "ping"),
                        accept: "\(ContentType.json), \(ContentType.sse)")
                )
            }
            let internalID = try await nextServerRequestID(transport)

            let note = makeNotificationBody(method: "notifications/message")
            try await transport.send(note, options: .init(relatedRequestID: .string(internalID)))

            let response = await responseTask.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream")
                return
            }
            sseStream = stream
        }

        // Transport dropped without disconnect(): off-actor respond/heartbeat must not retain it.
        #expect(await eventually { weakTransport.withLock { $0.value == nil } })

        let incomingResult = await outcome(within: .seconds(30)) {
            for try await _ in incoming {}
        }
        #expect(!incomingResult.didTimeOut)
        #expect(incomingResult.error == nil)

        let sseResult = await outcome(within: .seconds(30)) {
            for try await _ in sseStream {}
        }
        #expect(!sseResult.didTimeOut)
        #expect(sseResult.mcpError == .connectionClosed)
    }
}

/// Reads the next request the stateless transport handed to the server and
/// returns the internal JSON-RPC id it was given.
private func nextServerRequestID(_ transport: StatelessHTTPServerTransport) async throws -> String {
    for try await data in await transport.receive() {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let id = json?["id"] as? String { return id }
    }
    throw MCPError.connectionClosed
}

// MARK: - httpRequest(for:) / Server.HandlerContext

@Suite("Server.HandlerContext HTTP Tests")
struct ServerHandlerContextTests {

    // MARK: Stateful transport — httpRequest(for:)

    @Test("Stateful: httpRequest(for:) returns in-flight request, cleared after response")
    func testStatefulContextLifecycle() async throws {
        let sessionID = "test-session"
        let transport = makeStatefulTransport(
            sessionIDGenerator: FixedSessionIDGenerator(sessionID: sessionID)
        )
        _ = try await initializeSession(transport: transport, sessionID: sessionID)

        // POST a tools/list request with a distinctive Authorization header and path.
        let body = makeRequestBody(id: "42", method: "tools/list")
        let httpRequest = HTTPRequest(
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream",
                "Mcp-Session-Id": sessionID,
                "Authorization": "Bearer token-xyz",
            ],
            body: body,
            path: "/mcp"
        )
        let response = await transport.handleRequest(httpRequest)
        #expect(response.statusCode == 200)

        // In-flight: context surfaces through the protocol lookup.
        let inFlight = await transport.httpRequest(for: .string("42"))
        #expect(inFlight != nil)
        #expect(inFlight?.value(forHeader: "Authorization") == "Bearer token-xyz")
        #expect(inFlight?.path == "/mcp")

        // Drain the SSE stream in the background so the response routes cleanly.
        if case .stream(let stream) = response.body {
            Task { for try await _ in stream {} }
        }

        // Send the response — transport clears the context alongside the SSE map.
        try await transport.send(makeResponseBody(id: "42"))
        let deadline = ContinuousClock.now + .seconds(30)
        while await transport.httpRequest(for: .string("42")) != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        let afterResponse = await transport.httpRequest(for: .string("42"))
        #expect(afterResponse == nil)
    }

    @Test("Stateful: context cleared on session termination")
    func testStatefulContextClearedOnTerminate() async throws {
        let sessionID = "term-session"
        let transport = makeStatefulTransport(
            sessionIDGenerator: FixedSessionIDGenerator(sessionID: sessionID)
        )
        _ = try await initializeSession(transport: transport, sessionID: sessionID)

        // Register an in-flight request to populate the context map.
        let body = makeRequestBody(id: "7", method: "tools/list")
        _ = await transport.handleRequest(
            makeStatefulPOSTRequest(
                body: body,
                sessionID: sessionID,
                authorization: "Bearer keep"
            )
        )
        #expect(await transport.httpRequest(for: .string("7")) != nil)

        // DELETE terminates the session.
        _ = await transport.handleRequest(makeDELETERequest(sessionID: sessionID))

        #expect(await transport.httpRequest(for: .string("7")) == nil)
    }

    // MARK: Stateless transport — httpRequest(for:)

    @Test("Stateless: context available during handling, cleared after response")
    func testStatelessContextLifecycle() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()

        let httpRequest = HTTPRequest(
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Authorization": "Bearer stateless-token",
            ],
            body: makeRequestBody(id: "99", method: "tools/list"),
            path: "/mcp"
        )

        // handleRequest blocks until a response is sent — run it concurrently.
        let handleTask = Task { await transport.handleRequest(httpRequest) }

        // The context is keyed by the id the server sees.
        let internalID = try await nextServerRequestID(transport)
        let inFlight = await transport.httpRequest(for: .string(internalID))
        #expect(inFlight != nil)
        #expect(inFlight?.value(forHeader: "Authorization") == "Bearer stateless-token")
        #expect(inFlight?.path == "/mcp")

        // Send the response to unblock the waiter.
        try await transport.send(makeResponseBody(id: internalID))
        _ = await handleTask.value

        let afterResponse = await transport.httpRequest(for: .string(internalID))
        #expect(afterResponse == nil)

        await transport.disconnect()
    }

    @Test("Stateless: unknown request id returns nil")
    func testStatelessContextUnknownID() async throws {
        let transport = makeStatelessTransport()
        try await transport.connect()
        let none = await transport.httpRequest(for: .string("does-not-exist"))
        #expect(none == nil)
        await transport.disconnect()
    }

    // MARK: Server integration — end-to-end

    @Test("Server handler reads HTTP request via HandlerContext")
    func testServerHandlerReadsHTTPContext() async throws {
        actor Captured {
            var auth: String?
            var path: String?
            var id: ID?
            func record(auth: String?, path: String?, id: ID?) {
                self.auth = auth
                self.path = path
                self.id = id
            }
        }
        let captured = Captured()

        let transport = makeStatelessTransport()
        let server = Server(info: .init(name: "TestServer", version: "1.0"))

        await server.setHandler(for: CallTool.self) { _, context in
            await captured.record(
                auth: context.httpRequest?.value(forHeader: "Authorization"),
                path: context.httpRequest?.path,
                id: context.requestID
            )
            return CallTool.Result(content: [.text("ok")])
        }

        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": "call-1",
            "method": "tools/call",
            "params": ["name": "whoami"] as [String: Any],
        ])
        let httpRequest = HTTPRequest(
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Authorization": "Bearer server-integration-token",
            ],
            body: body,
            path: "/mcp"
        )

        let httpResponse = await transport.handleRequest(httpRequest)
        #expect(httpResponse.statusCode == 200)

        #expect(await captured.auth == "Bearer server-integration-token")
        #expect(await captured.path == "/mcp")
        // The stateless transport gives each in-flight request an internal id.
        #expect(await captured.id != nil)
        #expect(await captured.id != .string("call-1"))
        let reply = try JSONSerialization.jsonObject(with: #require(httpResponse.bodyData)) as? [String: Any]
        #expect(reply?["id"] as? String == "call-1")
    }

    @Test("Handler notifications carry the originating request ID")
    @available(*, deprecated, message: "Tests the deprecated logging API (SEP-2577)")
    func testHandlerNotificationsCarryRelatedRequestID() async throws {
        let transport = MockTransport()
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(logging: .init(), tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, context in
            try await context.log(level: .info, data: "from-handler")
            return CallTool.Result(content: [.text("ok")])
        }
        try await server.start(transport: transport)

        try await transport.queue(request: CallTool.request(.init(name: "t"), id: .string("call-7")))
        try await transport.waitForSentMessages(count: 2)
        try await server.log(level: .info, data: "outside-handler")

        let related = await transport.relatedRequestIDs
        #expect(related.first == .some(.string("call-7")))
        #expect(related.last == .some(nil))

        await server.stop()
    }

    @Test("Handler requests to the client carry the originating request ID")
    func testHandlerRequestsCarryRelatedRequestID() async throws {
        let transport = MockTransport()
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, context in
            _ = try await context.requestElicitation(message: "Confirm?")
            return CallTool.Result(content: [.text("ok", annotations: nil, meta: nil)])
        }
        try await server.start(transport: transport)

        try await transport.queue(request: CallTool.request(.init(name: "t"), id: .string("call-8")))
        try await transport.waitForSentMessages(count: 1)
        let outside = Task { try await server.requestElicitation(message: "Confirm?") }
        try await transport.waitForSentMessages(count: 2)

        #expect(await transport.relatedRequestIDs == [.string("call-8"), nil])
        #expect(await transport.sentMessages.allSatisfy { $0.contains("elicitation/create") })

        outside.cancel()
        await server.stop()
    }

    @Test("Non-HTTP transport yields nil httpRequest")
    func testNonHTTPTransportNilContext() async throws {
        actor Captured {
            var httpRequest: HTTPRequest?
            var sawDispatch = false
            func set(_ v: HTTPRequest?) { httpRequest = v; sawDispatch = true }
        }
        let captured = Captured()

        let transport = MockTransport()
        let server = Server(info: .init(name: "TestServer", version: "1.0"))

        // Start first — `start` calls registerDefaultHandlers which would otherwise
        // clobber our override.
        try await server.start(transport: transport)

        // Override the Ping handler so we can observe the handler context during dispatch.
        await server.setHandler(for: Ping.self) { _, context in
            await captured.set(context.httpRequest)
            return .init()
        }

        try await transport.queue(request: Ping.request(.init()))

        // Wait for dispatch.
        let deadline = ContinuousClock.now + .seconds(30)
        while await !captured.sawDispatch, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(await captured.sawDispatch == true)
        #expect(await captured.httpRequest == nil)

        await server.stop()
        await transport.disconnect()
    }
}

@Suite("Stateful replay store")
struct StatefulReplayStoreTests {
    @Test("A quiet stream can be resumed after other streams filled the store")
    func quietStreamSurvives() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [], eventStoreCapacity: 3)
        let sessionID = try await initializeSession(transport: transport)
        // Open the GET stream and read its priming event.
        let get = await transport.handleRequest(makeGETRequest(sessionID: sessionID))
        guard case .stream(let events) = get.body else {
            Issue.record("expected a stream")
            return
        }
        var iterator = events.makeAsyncIterator()
        let priming = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
        let primingID = try #require(
            priming.split(separator: "\n").first { $0.hasPrefix("id: ") }.map { String($0.dropFirst(4)) })

        // Traffic of request streams fills the store many times over.
        for index in 0..<10 {
            let response = Data(#"{"jsonrpc":"2.0","id":"x\#(index)","result":{}}"#.utf8)
            try await transport.send(response, options: TransportSendOptions(relatedRequestID: .string("x\(index)")))
        }
        let resumed = await transport.handleRequest(makeGETRequest(sessionID: sessionID, lastEventID: primingID))
        #expect(resumed.statusCode == 200)
        await transport.disconnect()
    }

    @Test("The store keeps at most its byte capacity, and always the newest event")
    func byteCapacity() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [], eventStoreByteCapacity: 1000)
        _ = try await initializeSession(transport: transport)
        let big = String(repeating: "x", count: 400)
        for _ in 0..<5 {
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(big)"}}"#.utf8))
        }
        #expect(await transport.storedEventIDs.count == 2)
        let huge = String(repeating: "y", count: 5000)
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(huge)"}}"#.utf8))
        #expect(await transport.storedEventIDs.count == 1)
        await transport.disconnect()
    }

    @Test("Evicted events release their payloads immediately instead of retaining until compaction")
    func evictedPayloadsReleasedImmediately() async throws {
        let cap = 512 << 10
        let payloadSize = 256 << 10
        let transport = StatefulHTTPServerTransport(
            validators: [], eventStoreCapacity: 1000, eventStoreByteCapacity: cap)
        _ = try await initializeSession(transport: transport)
        let payload = String(repeating: "a", count: payloadSize)
        let message = Data(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(payload)"}}"#.utf8)
        // 30 events stays well below the 256-slot compaction threshold, so retaining
        // evicted slots would keep ~7.5 MiB live instead of <= cap.
        for _ in 0..<30 {
            try await transport.send(message)
        }
        let retained = await transport.retainedStoredEventBytes
        #expect(retained <= cap, "Evicted buffers must not remain retained (got \(retained) bytes, cap \(cap))")
        await transport.disconnect()
        #expect(await transport.retainedStoredEventBytes == 0)
    }

    @Test("A malformed or unknown Last-Event-ID gets 400")
    func unknownEventID() async throws {
        let transport = StatefulHTTPServerTransport(validators: [])
        let sessionID = try await initializeSession(transport: transport)
        // Events 3 to 5 of the standalone stream, stored while no GET is open.
        for _ in 0..<3 {
            try await transport.send(makeNotificationBody(method: "notifications/tools/list_changed"))
        }
        #expect(await transport.storedEventIDs.suffix(3) == ["g_3", "g_4", "g_5"])
        let unknown = [
            "garbage", "nope_1", "_GET_stream_99999",
            // A known stream, past the newest event.
            "g_99999",
            // A request that is not open; other spellings of a number id;
            // the empty string id, which no request has; an unknown prefix.
            "n7_1", "n01_1", "n+1_1", "s_1", "x_1",
            // Other spellings of the counter.
            "g_03", "g_+3", "g_-1",
        ]
        for lastEventID in unknown {
            let response = await transport.handleRequest(makeGETRequest(sessionID: sessionID, lastEventID: lastEventID))
            #expect(response.statusCode == 400, "\(lastEventID)")
        }
        let resumed = await transport.handleRequest(makeGETRequest(sessionID: sessionID, lastEventID: "g_3"))
        #expect(resumed.statusCode == 200)
        await transport.disconnect()
    }
}


// MARK: - Validators

/// The names of the validators that ran, in order.
private actor ValidatorLog {
    private(set) var names: [String] = []
    func append(_ name: String) { names.append(name) }
}

/// A validator that records that it ran, optionally after waiting on a gate.
private struct RecordingValidator: HTTPRequestValidator {
    let name: String
    let log: ValidatorLog
    var gate: ValidationGate?
    var response: HTTPResponse?

    func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        if let gate { await gate.wait() }
        await log.append(name)
        return response
    }
}

@Suite("HTTP request validators")
struct HTTPRequestValidatorTests {
    @Test("defaultValidators are the documented validators, in order")
    func defaultValidators() throws {
        let localhost = OriginValidator.localhost()

        let stateful = StatefulHTTPServerTransport.defaultValidators
        #expect(
            stateful.map { "\(type(of: $0))" } == [
                "OriginValidator", "AcceptHeaderValidator", "ContentTypeValidator", "ProtocolVersionValidator",
                "SessionValidator",
            ])
        let statefulOrigin = try #require(stateful.first as? OriginValidator)
        #expect(statefulOrigin.allowedHosts == localhost.allowedHosts)
        #expect(statefulOrigin.allowedOrigins == localhost.allowedOrigins)
        #expect((stateful[1] as? AcceptHeaderValidator)?.mode == .requiresEventStream)

        let stateless = StatelessHTTPServerTransport.defaultValidators
        #expect(
            stateless.map { "\(type(of: $0))" } == [
                "OriginValidator", "AcceptHeaderValidator", "ContentTypeValidator", "ProtocolVersionValidator",
            ])
        let statelessOrigin = try #require(stateless.first as? OriginValidator)
        #expect(statelessOrigin.allowedHosts == localhost.allowedHosts)
        #expect(statelessOrigin.allowedOrigins == localhost.allowedOrigins)
        #expect((stateless[1] as? AcceptHeaderValidator)?.mode == .requiresJSON)
    }

    @Test(
        "StandardValidationPipeline awaits its validators in order and stops at the first response",
        .timeLimit(.minutes(1)))
    func pipelineOrder() async throws {
        let log = ValidatorLog()
        let gate = ValidationGate()
        let pipeline = StandardValidationPipeline(validators: [
            RecordingValidator(name: "first", log: log, gate: gate),
            RecordingValidator(name: "second", log: log, response: .error(statusCode: 403, .invalidRequest("no"))),
            RecordingValidator(name: "third", log: log),
        ])
        let validation = Task {
            await pipeline.validate(
                HTTPRequest(method: "POST", path: "/mcp"), context: HTTPValidationContext(method: "POST"))
        }
        #expect(await eventually { await gate.arrivals == 1 })
        // The second validator waits for the first.
        #expect(await log.names.isEmpty)

        await gate.open()
        #expect(await validation.value?.statusCode == 403)
        #expect(await log.names == ["first", "second"])
    }

    @Test("ContentTypeValidator matches application/json case-insensitively and rejects malformed values")
    func contentTypeValidatorMediaTypeParsing() {
        let validator = ContentTypeValidator()
        let postContext = HTTPValidationContext(method: "POST")

        let accepted = [
            "application/json",
            "Application/JSON",
            "APPLICATION/JSON; charset=utf-8",
            "Application/Json;charset=\"utf-8\"",
            "\tapplication/JSON ; version=\"1,2\"; charset=utf-8",
            "application/json;",
            "application/json; ; charset=utf-8",
            "application/json; ext=\"a\\\"b,c\"",
            "application/json; ext=\"a\\\\\"",
        ]
        for header in accepted {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.contentType: header])
            #expect(validator.validate(request, context: postContext) == nil, "Expected 200/pass for Content-Type: \(header)")
        }

        let rejected = [
            "",
            "text/plain",
            "application/jsonl",
            "application/json-seq",
            "application/json+ld",
            "application / json",
            "; application/json",
            "text/plain; application/json",
            "application/json; charset=utf-8, text/plain",
            "application/json; charset=\"utf-8",
            "application/json; charset=\"utf-8\"trailing",
            "application/json; ext=\"a\\\"",
            "application/json; ext=\"a\nb\"",
            "application/json; ext=\"a\rb\"",
            "application/json; ext=\"a\0b\"",
            "application/json; ext=\"a\u{7F}b\"",
            "application/json; ext=\"a\\\nb\"",
            "application/json; charset = utf-8",
            "application/json; charset= utf-8",
            "application/json; charset",
            "application/json; =utf-8",
            "application/json; charset=",
            "application/json; charset=utf/8",
            "\u{00A0}application/json",
        ]
        for header in rejected {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.contentType: header])
            #expect(
                validator.validate(request, context: postContext)?.statusCode == 415,
                "Expected 415 for Content-Type: \(header)")
        }

        // Missing Content-Type header on POST.
        #expect(validator.validate(HTTPRequest(method: "POST"), context: postContext)?.statusCode == 415)

        // Repeated Content-Type header field lines and mixed-case duplicate keys (RFC 9110 §5.3).
        let repeatedMixed = HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.contentType, "application/json; charset=utf-8"),
                (HTTPHeaderName.contentType, "text/plain"),
            ])
        #expect(validator.validate(repeatedMixed, context: postContext)?.statusCode == 415)

        let repeatedSame = HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.contentType, "application/json"),
                (HTTPHeaderName.contentType, "application/json"),
            ])
        #expect(validator.validate(repeatedSame, context: postContext)?.statusCode == 415)

        let repeatedDictionaryKeys = HTTPRequest(
            method: "POST",
            headers: ["Content-Type": "application/json", "content-type": "application/json"])
        #expect(validator.validate(repeatedDictionaryKeys, context: postContext)?.statusCode == 415)

        // Non-POST requests are exempt.
        #expect(
            validator.validate(
                HTTPRequest(method: "GET", headers: [HTTPHeaderName.contentType: "text/plain"]),
                context: HTTPValidationContext(method: "GET")) == nil)
    }

    @Test("AcceptHeaderValidator parses media ranges case-insensitively and honors exact match and q=0")
    func acceptHeaderValidatorMediaRangeParsing() {
        let sseValidator = AcceptHeaderValidator(mode: .requiresEventStream)
        let jsonValidator = AcceptHeaderValidator(mode: .requiresJSON)
        let postContext = HTTPValidationContext(method: "POST")
        let getContext = HTTPValidationContext(method: "GET")

        // Missing Accept header is rejected for POST (both modes) and GET.
        #expect(jsonValidator.validate(HTTPRequest(method: "POST"), context: postContext)?.statusCode == 406)
        #expect(sseValidator.validate(HTTPRequest(method: "POST"), context: postContext)?.statusCode == 406)
        #expect(sseValidator.validate(HTTPRequest(method: "GET"), context: getContext)?.statusCode == 406)
        #expect(jsonValidator.validate(HTTPRequest(method: "GET"), context: getContext)?.statusCode == 406)

        // Equal-argument internal helper contract.
        let jsonOnlyReq = HTTPRequest(method: "POST", headers: [HTTPHeaderName.accept: "Application/JSON"])
        let equalAccepted = HTTPMediaType.accepts(ContentType.json, and: ContentType.json, in: jsonOnlyReq)
        #expect(equalAccepted.first && equalAccepted.second)
        let equalRejected = HTTPMediaType.accepts(ContentType.sse, and: ContentType.sse, in: jsonOnlyReq)
        #expect(!equalRejected.first && !equalRejected.second)

        let acceptedBoth = [
            "application/json, text/event-stream",
            "Application/JSON, Text/Event-Stream",
            "APPLICATION/JSON; charset=utf-8; q=0.9, TEXT/EVENT-STREAM; Q=0.8",
            "application/json; ext=\"a;q=0\", text/event-stream; ext=\"b,c\"; q=1.000",
            "application/json; q=0.001, text/event-stream; q=1.",
            "application/json; q=0.8; ext, text/event-stream; q=0.5; ext=1; flag",
            "application/json; q=0.8; ext=\"a;b\", text/event-stream; q=1",
            ", Application/JSON ; , Text/Event-Stream ;;",
            "application/json; charset=latin1; q=0, application/json; charset=utf-8; q=1, text/event-stream",
        ]
        for header in acceptedBoth {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.accept: header])
            #expect(sseValidator.validate(request, context: postContext) == nil, "Expected pass for Accept: \(header)")
            #expect(jsonValidator.validate(request, context: postContext) == nil, "Expected pass for Accept: \(header)")
        }

        // Multiple Accept field lines and mixed-case dictionary keys.
        let multiLine = HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.accept, "Application/JSON"),
                (HTTPHeaderName.accept, "Text/Event-Stream"),
            ])
        #expect(sseValidator.validate(multiLine, context: postContext) == nil)

        // Bare q=0 on a second Accept field line vetoes an earlier positive line.
        let multiLineVeto = HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.accept, "application/json"),
                (HTTPHeaderName.accept, "application/json; q=0"),
            ])
        #expect(jsonValidator.validate(multiLineVeto, context: postContext)?.statusCode == 406)

        let multiCaseKeys = HTTPRequest(
            method: "POST",
            headers: ["Accept": "Application/JSON", "accept": "Text/Event-Stream"])
        #expect(sseValidator.validate(multiCaseKeys, context: postContext) == nil)

        // GET accepts mixed-case text/event-stream.
        for header in ["Text/Event-Stream", "text/html; q=0.5, TEXT/EVENT-STREAM; Q=0.9"] {
            let request = HTTPRequest(method: "GET", headers: [HTTPHeaderName.accept: header])
            #expect(sseValidator.validate(request, context: getContext) == nil, "Expected GET pass for Accept: \(header)")
            #expect(jsonValidator.validate(request, context: getContext) == nil, "Expected GET pass for Accept: \(header)")
        }

        // Invalid prefixes, substrings, q=0, malformed q, quoted smuggling, and wildcards -> 406.
        let rejectedJSON = [
            "",
            "application/jsonl",
            "application/json-seq",
            "application/json+ld",
            "application / json",
            "; application/json",
            "application/json; q=0",
            "application/json; q=0.0",
            "application/json; q=0.00",
            "application/json; q=0.000",
            "application/json; q=0.",
            "Application/JSON; Q=0",
            "application/json; charset=utf-8; q=0",
            "application/json; ext=\"a\\\"b\"; q=0",
            "application/json; q=0.0000",
            "application/json; q=01",
            "application/json; q=10",
            "application/json; q=0.a",
            "application/json; q=1.a",
            "application/json; q=1.5",
            "application/json; q=2",
            "application/json; q=-0.5",
            "application/json; q=abc",
            "application/json; q=",
            "application/json; q=\"0\"",
            "application/json; q",
            "application/json; q = 0",
            "application/json; q=0; q=1",
            "application/json; q=1; q=0",
            "application/json; charset",
            "application/json; charset; q=0.8",
            "application/json; q=0.8; q",
            "application/json; q=0.8; bad/ext",
            "application/json, application/json; q=0",
            "application/json; q=0, application/json",
            "application/json, application/json; q=0; ext=1",
            "application/json; charset=utf-8; q=1, application/json; q=0",
            "application/json; ext=\"a\nb\"",
            "application/json; ext=\"a\u{7F}b\"",
            "application/json; ext=\"a\\\rb\"",
            "text/plain; ext=\"foo, application/json\"",
            "text/plain; ext=\"unterminated, application/json",
            "application/json; ext=\"unterminated",
            "*/*",
            "application/*",
            "text/*",
        ]
        for header in rejectedJSON {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.accept: header])
            #expect(
                jsonValidator.validate(request, context: postContext)?.statusCode == 406,
                "Expected 406 (requiresJSON) for Accept: \(header)")
        }

        let rejectedEventStreamPOST = [
            "application/json, text/event-stream2",
            "application/json, text/event-stream-v2",
            "application/json, text/event-stream; q=0",
            "application/json, text/event-stream, text/event-stream; q=0",
            "application/json; q=0, text/event-stream",
            "application/json, text/plain; ext=\"a, text/event-stream\"",
            "*/*",
        ]
        for header in rejectedEventStreamPOST {
            let request = HTTPRequest(method: "POST", headers: [HTTPHeaderName.accept: header])
            #expect(
                sseValidator.validate(request, context: postContext)?.statusCode == 406,
                "Expected 406 (requiresEventStream) for Accept: \(header)")
        }

        let rejectedGET = [
            "text/event-stream2",
            "text/event-stream; q=0",
            "Text/Event-Stream; Q=0.000",
            "text/event-stream, text/event-stream; q=0",
            "text/plain; ext=\"a, text/event-stream\"",
            "text/*",
            "*/*",
        ]
        for header in rejectedGET {
            let request = HTTPRequest(method: "GET", headers: [HTTPHeaderName.accept: header])
            #expect(
                sseValidator.validate(request, context: getContext)?.statusCode == 406,
                "Expected 406 (GET) for Accept: \(header)")
        }
    }

    @Test("StatefulHTTPServerTransport handles mixed-case media types and rejects invalid prefixes and q=0", .timeLimit(.minutes(2)))
    func statefulTransportMediaTypeAndAcceptValidation() async throws {
        let transport = StatefulHTTPServerTransport(keepAliveInterval: nil)
        try await transport.connect()
        do {
            let initBody = Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8)

            // Invalid prefix, q=0, and leading semicolon rejected before creating a session.
            let badPrefix = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        HTTPHeaderName.contentType: "application/json",
                        HTTPHeaderName.accept: "application/jsonl, text/event-stream",
                    ],
                    body: initBody))
            #expect(badPrefix.statusCode == 406)
            #expect(badPrefix.headers[HTTPHeaderName.sessionID] == nil)

            let zeroQuality = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        HTTPHeaderName.contentType: "application/json",
                        HTTPHeaderName.accept: "application/json; q=0, text/event-stream",
                    ],
                    body: initBody))
            #expect(zeroQuality.statusCode == 406)
            #expect(zeroQuality.headers[HTTPHeaderName.sessionID] == nil)

            let leadingSemicolon = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        HTTPHeaderName.contentType: "; application/json",
                        HTTPHeaderName.accept: "application/json, text/event-stream",
                    ],
                    body: initBody))
            #expect(leadingSemicolon.statusCode == 415)
            #expect(leadingSemicolon.headers[HTTPHeaderName.sessionID] == nil)

            // Mixed-case Content-Type and Accept succeed on initialize and GET.
            let initialized = await transport.handleRequest(
                HTTPRequest(
                    method: "POST",
                    headers: [
                        HTTPHeaderName.contentType: "Application/JSON; charset=utf-8",
                        HTTPHeaderName.accept: "Application/JSON, Text/Event-Stream",
                    ],
                    body: initBody))
            #expect(initialized.statusCode == 200)
            let sessionID = try #require(initialized.headers[HTTPHeaderName.sessionID])

            // Invalid GET Accept headers are rejected with 406 without disclosing the session ID.
            for badGetAccept in ["text/event-stream; q=0", "text/event-stream2"] {
                let badGet = await transport.handleRequest(
                    HTTPRequest(
                        method: "GET",
                        headers: [
                            HTTPHeaderName.sessionID: sessionID,
                            HTTPHeaderName.accept: badGetAccept,
                        ]))
                #expect(badGet.statusCode == 406, "Expected 406 on GET for Accept: \(badGetAccept)")
                #expect(badGet.headers[HTTPHeaderName.sessionID] == nil)
            }

            let getResponse = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.accept: "Text/Event-Stream; Q=0.8",
                    ]))
            #expect(getResponse.statusCode == 200)
            #expect(getResponse.headers[HTTPHeaderName.contentType] == ContentType.sse)
            guard case .stream = getResponse.body else {
                Issue.record("Expected SSE stream on GET, got non-stream body")
                await transport.disconnect()
                return
            }
        } catch {
            await transport.disconnect()
            throw error
        }
        await transport.disconnect()
    }
}

// MARK: - Suspension Probes

/// Records that a job ran.
private final class JobMark: Sendable {
    private let state = Mutex(false)
    var isSet: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Tells whether a call suspends: a job enqueued on the probe's actor
/// before the call can run only while the call is suspended.
private actor SuspensionProbe {
    func otherJobRan(during validation: StandardValidationPipeline, request: HTTPRequest) async -> Bool {
        let mark = JobMark()
        let other = Task { self.run(mark) }
        _ = await validation.validateInline(request, context: HTTPValidationContext(method: request.method))
        let ran = mark.isSet
        await other.value
        return ran
    }

    /// The same through the public, nonisolated `validate`, which leaves
    /// the actor.
    func otherJobRan(duringPublicValidate validation: StandardValidationPipeline, request: HTTPRequest) async -> Bool {
        let mark = JobMark()
        let other = Task { self.run(mark) }
        _ = await validation.validate(request, context: HTTPValidationContext(method: request.method))
        let ran = mark.isSet
        await other.value
        return ran
    }

    private func run(_ mark: JobMark) { mark.set() }
}

extension StatefulHTTPServerTransport {
    /// Handles `request`, and tells whether another job on the transport ran
    /// meanwhile, which it can only while the handling is suspended.
    fileprivate func handleRequestReportingSuspension(_ request: HTTPRequest) async -> (HTTPResponse, suspended: Bool) {
        let mark = JobMark()
        let other = Task { self.run(mark) }
        let response = await handleRequest(request)
        let suspended = mark.isSet
        await other.value
        return (response, suspended)
    }

    private func run(_ mark: JobMark) { mark.set() }
}

extension StatelessHTTPServerTransport {
    /// Handles `request`, and tells whether another job on the transport ran
    /// meanwhile, which it can only while the handling is suspended.
    fileprivate func handleRequestReportingSuspension(_ request: HTTPRequest) async -> (HTTPResponse, suspended: Bool) {
        let mark = JobMark()
        let other = Task { self.run(mark) }
        let response = await handleRequest(request)
        let suspended = mark.isSet
        await other.value
        return (response, suspended)
    }

    private func run(_ mark: JobMark) { mark.set() }
}

@Suite("HTTP request validation without suspension")
struct SynchronousValidationTests {
    @Test("The default validators run without suspending, and an async validator suspends")
    func pipelineRunsSynchronousValidatorsInline() async {
        let probe = SuspensionProbe()
        let post = makeStatefulPOSTRequest(body: makeRequestBody(), sessionID: "s")
        for defaults in [StatefulHTTPServerTransport.defaultValidators, StatelessHTTPServerTransport.defaultValidators] {
            // Nested in a pipeline too: its members run inline as well.
            let nested = StandardValidationPipeline(validators: [StandardValidationPipeline(validators: defaults)])
            #expect(await probe.otherJobRan(during: nested, request: post) == false)
            // The probe sees the suspension of the public `validate`.
            #expect(await probe.otherJobRan(duringPublicValidate: nested, request: post) == true)
        }
        let bearer = BearerTokenValidator(
            resourceMetadataURL: authResourceMetadataURL, resourceIdentifier: authResourceIdentifier,
            tokenVerifier: { _, _, _ in .valid(BearerTokenInfo()) })
        let withBearer = StandardValidationPipeline(validators: [bearer])
        #expect(await probe.otherJobRan(during: withBearer, request: post) == true)
    }

    @Test("With the default validators the stateful transport handles a request without suspending")
    func statefulHandlesRequestsAtomically() async throws {
        let transport = StatefulHTTPServerTransport()
        try await transport.connect()
        let (response, suspended) = await transport.handleRequestReportingSuspension(
            makeStatefulPOSTRequest(body: makeInitializeBody()))
        #expect(response.statusCode == 200)
        #expect(suspended == false)
        await transport.disconnect()

        // The probe sees a suspension when a validator awaits.
        let authenticated = makeAuthenticatedStatefulTransport { _, _, _ in .valid(BearerTokenInfo()) }
        try await authenticated.connect()
        let (_, awaited) = await authenticated.handleRequestReportingSuspension(
            makeStatefulPOSTRequest(body: makeInitializeBody(), authorization: "Bearer t"))
        #expect(awaited == true)
        await authenticated.disconnect()
    }

    @Test("With the default validators the stateless transport handles a notification without suspending")
    func statelessHandlesRequestsAtomically() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        let (response, suspended) = await transport.handleRequestReportingSuspension(
            makeStatelessPOSTRequest(body: makeNotificationBody()))
        #expect(response.statusCode == 202)
        #expect(suspended == false)
        await transport.disconnect()
    }
    @Test("BearerTokenValidator supports async requiresAuthentication and challengeScopeProvider closures")
    func bearerTokenValidatorAsyncClosures() async {
        actor PolicyStore {
            var verifiedTokens: [String] = []

            func requiresAuth(path: String) async -> Bool {
                await Task.yield()
                return path != "/health"
            }

            func scopes(for path: String) async -> Set<String> {
                await Task.yield()
                return ["read:\(path)"]
            }

            func recordVerifiedToken(_ token: String) {
                verifiedTokens.append(token)
            }
        }
        let policy = PolicyStore()
        let validator = BearerTokenValidator(
            resourceMetadataURL: authResourceMetadataURL,
            resourceIdentifier: authResourceIdentifier,
            tokenVerifier: { token, _, _ in
                await policy.recordVerifiedToken(token)
                return .invalidToken(errorDescription: "bad")
            },
            challengeScopeProvider: { request, _ in
                await policy.scopes(for: request.path ?? "")
            },
            requiresAuthentication: { request, _ in
                await policy.requiresAuth(path: request.path ?? "")
            }
        )
        let getContext = HTTPValidationContext(method: "GET")
        let postContext = HTTPValidationContext(method: "POST")

        let healthRequest = HTTPRequest(method: "GET", headers: [:], path: "/health")
        #expect(await validator.validate(healthRequest, context: getContext) == nil)

        // Missing Authorization header (.none branch).
        let mcpRequest = HTTPRequest(method: "POST", headers: [:], path: "/mcp")
        let missingResponse = await validator.validate(mcpRequest, context: postContext)
        #expect(missingResponse?.statusCode == 401)
        #expect(missingResponse?.headers[HTTPHeaderName.wwwAuthenticate]?.contains("read:/mcp") == true)

        // Malformed Authorization header (.malformed branch).
        let malformedRequest = HTTPRequest(
            method: "POST", headers: [HTTPHeaderName.authorization: "Bearer"], path: "/mcp/malformed")
        let malformedResponse = await validator.validate(malformedRequest, context: postContext)
        #expect(malformedResponse?.statusCode == 400)
        #expect(malformedResponse?.headers[HTTPHeaderName.wwwAuthenticate]?.contains("read:/mcp/malformed") == true)

        // Invalid token (reaches tokenVerifier and post-verification .invalidToken challenge branch).
        let badTokenRequest = HTTPRequest(
            method: "POST", headers: [HTTPHeaderName.authorization: "Bearer bad-token"], path: "/mcp/verify")
        let invalidResponse = await validator.validate(badTokenRequest, context: postContext)
        #expect(invalidResponse?.statusCode == 401)
        #expect(invalidResponse?.headers[HTTPHeaderName.wwwAuthenticate]?.contains("read:/mcp/verify") == true)
        #expect(await policy.verifiedTokens == ["bad-token"])
    }
}

// MARK: - HTTPResponse & HTTPServerTransport Tests

@Suite("HTTPResponse and HTTPServerTransport")
struct HTTPResponseAndProtocolTests {
    @Test("HTTPResponse factories set statusCode, headers, body, and bodyData")
    func testHTTPResponseFactories() async throws {
        let accepted = HTTPResponse.accepted()
        #expect(accepted.statusCode == 202)
        #expect(accepted.headers.isEmpty)
        if case .empty = accepted.body {} else { Issue.record("Expected .empty body") }
        #expect(accepted.bodyData == nil)

        let acceptedWithHeaders = HTTPResponse.accepted(headers: ["X-Trace": "a"])
        #expect(acceptedWithHeaders.statusCode == 202)
        #expect(acceptedWithHeaders.headers == ["X-Trace": "a"])
        #expect(acceptedWithHeaders.bodyData == nil)

        let ok = HTTPResponse.ok()
        #expect(ok.statusCode == 200)
        #expect(ok.headers.isEmpty)
        if case .empty = ok.body {} else { Issue.record("Expected .empty body") }
        #expect(ok.bodyData == nil)

        let okWithHeaders = HTTPResponse.ok(headers: [HTTPHeaderName.sessionID: "s1"])
        #expect(okWithHeaders.statusCode == 200)
        #expect(okWithHeaders.headers == [HTTPHeaderName.sessionID: "s1"])
        #expect(okWithHeaders.bodyData == nil)

        let payload = Data(#"{"ok":true}"#.utf8)
        let defaultData = HTTPResponse.data(payload)
        #expect(defaultData.statusCode == 200)
        #expect(defaultData.headers.isEmpty)
        if case .data(let bytes) = defaultData.body {
            #expect(bytes == payload)
        } else {
            Issue.record("Expected .data body")
        }
        #expect(defaultData.bodyData == payload)

        let customData = HTTPResponse.data(
            payload, statusCode: 201, headers: [HTTPHeaderName.contentType: "application/json"])
        #expect(customData.statusCode == 201)
        #expect(customData.headers == [HTTPHeaderName.contentType: "application/json"])
        #expect(customData.bodyData == payload)

        let chunk = Data("data: hi\n\n".utf8)
        let (sse, continuation) = AsyncThrowingStream<Data, any Swift.Error>.makeStream()
        continuation.yield(chunk)
        continuation.finish()
        let streamed = HTTPResponse.stream(sse, headers: [HTTPHeaderName.contentType: "text/event-stream"])
        #expect(streamed.statusCode == 200)
        #expect(streamed.headers == [HTTPHeaderName.contentType: "text/event-stream"])
        #expect(streamed.bodyData == nil)
        guard case .stream(let responseStream) = streamed.body else {
            Issue.record("Expected .stream body")
            return
        }
        var chunks: [Data] = []
        for try await item in responseStream { chunks.append(item) }
        #expect(chunks == [chunk])
    }

    @Test("HTTPResponse.error encodes golden JSON-RPC error bodies and applies headers and withRequestID")
    func testHTTPResponseErrorEncodingAndWithRequestID() throws {
        // Default: id is explicitly null, Content-Type is application/json.
        let basic = HTTPResponse.error(statusCode: 400, .invalidRequest("bad"))
        #expect(basic.statusCode == 400)
        #expect(basic.headers == [HTTPHeaderName.contentType: "application/json"])
        let basicData = try #require(basic.bodyData)
        if case .data(let bytes) = basic.body {
            #expect(bytes == basicData)
        } else {
            Issue.record("Expected .data body for error response")
        }
        let basicObject = try #require(try JSONDecoder().decode(Value.self, from: basicData).objectValue)
        #expect(Set(basicObject.keys) == ["jsonrpc", "id", "error"])
        #expect(basicObject["jsonrpc"] == "2.0")
        #expect(basicObject["id"] == .null)
        #expect(
            basicObject["error"] == [
                "code": .int(MCPError.Code.invalidRequest.rawValue),
                "message": "Invalid Request: bad",
                "data": ["detail": "bad"],
            ])

        // With explicit id, sessionID, and extraHeaders.
        let full = HTTPResponse.error(
            statusCode: 401,
            .methodNotFound("missing"),
            id: .number(7),
            sessionID: "sess-1",
            headers: [HTTPHeaderName.wwwAuthenticate: "Bearer"])
        #expect(full.statusCode == 401)
        #expect(
            full.headers == [
                HTTPHeaderName.contentType: "application/json",
                HTTPHeaderName.sessionID: "sess-1",
                HTTPHeaderName.wwwAuthenticate: "Bearer",
            ])
        let fullBody = try #require(full.bodyData)
        let fullObject = try #require(try JSONDecoder().decode(Value.self, from: fullBody).objectValue)
        #expect(Set(fullObject.keys) == ["jsonrpc", "id", "error"])
        #expect(fullObject["jsonrpc"] == "2.0")
        #expect(fullObject["id"] == 7)
        #expect(
            fullObject["error"] == [
                "code": .int(MCPError.Code.methodNotFound.rawValue),
                "message": "Method not found: missing",
                "data": ["detail": "missing"],
            ])

        // extraHeaders can override Content-Type.
        let overridden = HTTPResponse.error(
            statusCode: 404,
            .invalidRequest("gone"),
            id: .string("req-1"),
            headers: [HTTPHeaderName.contentType: "application/problem+json"])
        #expect(overridden.headers == [HTTPHeaderName.contentType: "application/problem+json"])
        let overriddenBody = try #require(overridden.bodyData)
        let overriddenObject = try #require(
            try JSONDecoder().decode(Value.self, from: overriddenBody).objectValue)
        #expect(overriddenObject["id"] == "req-1")

        // withRequestID fills in a missing id and preserves status, headers, and error.
        let withSession = HTTPResponse.error(
            statusCode: 400, .invalidRequest("bad"), sessionID: "s-9", headers: ["X-Custom": "v"])
        let stamped = withSession.withRequestID(.string("req-9"))
        #expect(stamped.statusCode == 400)
        #expect(stamped.headers == withSession.headers)
        let stampedBody = try #require(stamped.bodyData)
        let stampedObject = try #require(
            try JSONDecoder().decode(Value.self, from: stampedBody).objectValue)
        #expect(Set(stampedObject.keys) == ["jsonrpc", "id", "error"])
        #expect(stampedObject["jsonrpc"] == "2.0")
        #expect(stampedObject["id"] == "req-9")
        #expect(
            stampedObject["error"] == [
                "code": .int(MCPError.Code.invalidRequest.rawValue),
                "message": "Invalid Request: bad",
                "data": ["detail": "bad"],
            ])

        // withRequestID does not overwrite an existing id, and nil is a no-op.
        #expect(stamped.withRequestID(.number(10)).bodyData == stamped.bodyData)
        #expect(full.withRequestID(.string("other")).bodyData == full.bodyData)
        #expect(withSession.withRequestID(nil).bodyData == withSession.bodyData)

        // Non-error responses are returned unchanged by withRequestID.
        let accepted = HTTPResponse.accepted(headers: ["X-A": "1"])
        let acceptedAfter = accepted.withRequestID(.string("r1"))
        #expect(acceptedAfter.statusCode == 202)
        #expect(acceptedAfter.headers == ["X-A": "1"])
        #expect(acceptedAfter.bodyData == nil)

        let rawData = HTTPResponse.data(Data("raw".utf8), statusCode: 200)
        #expect(rawData.withRequestID(.string("r1")).bodyData == Data("raw".utf8))
    }

    @Test("StatefulHTTPServerTransport and StatelessHTTPServerTransport conform to HTTPServerTransport")
    func testHTTPServerTransportProtocolConformance() async throws {
        func sendThroughGeneric(_ request: HTTPRequest, to transport: some HTTPServerTransport) async -> HTTPResponse {
            await transport.handleRequest(request)
        }
        func sendThroughExistential(_ request: HTTPRequest, to transport: any HTTPServerTransport) async -> HTTPResponse {
            await transport.handleRequest(request)
        }

        let stateful = makeStatefulTransport()
        try await stateful.connect()
        let statefulInit = makeStatefulPOSTRequest(body: makeInitializeBody(id: "g1"))
        let statefulResponse = await sendThroughGeneric(statefulInit, to: stateful)
        #expect(statefulResponse.statusCode == 200)
        let sessionID = try #require(statefulResponse.headers[HTTPHeaderName.sessionID])
        if case .stream(let stream) = statefulResponse.body {
            _ = Task { for try await _ in stream {} }
        }
        let statefulNotif = makeStatefulPOSTRequest(body: makeNotificationBody(), sessionID: sessionID)
        let statefulNotifResponse = await sendThroughExistential(statefulNotif, to: stateful)
        #expect(statefulNotifResponse.statusCode == 202)
        await stateful.disconnect()

        let stateless = makeStatelessTransport()
        try await stateless.connect()
        let statelessNotif = makeStatelessPOSTRequest(body: makeNotificationBody())
        let genericStateless = await sendThroughGeneric(statelessNotif, to: stateless)
        #expect(genericStateless.statusCode == 202)
        let existentialStateless = await sendThroughExistential(statelessNotif, to: stateless)
        #expect(existentialStateless.statusCode == 202)
        await stateless.disconnect()
    }
}

@Suite("StatefulHTTPServerTransport SSE Backpressure", .serialized, .timeLimit(.minutes(2)))
struct StatefulHTTPServerTransportBackpressureTests {
    // Every transport here turns keep-alives off: these tests assert exact chunk counts
    // and order, which a keep-alive comment on a stalled runner would shift.
    private func initializeSession(
        transport: StatefulHTTPServerTransport
    ) async throws -> String {
        try await transport.connect()
        let initBody = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#
                .utf8
        )
        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.accept: "\(ContentType.json), \(ContentType.sse)",
                    HTTPHeaderName.contentType: ContentType.json,
                ],
                body: initBody
            )
        )
        let sessionID = try #require(response.headers[HTTPHeaderName.sessionID])
        let initReply = Data(
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"test","version":"1.0"}}}"#
                .utf8
        )
        try await transport.send(initReply)
        return sessionID
    }

    private func makeNotification(seq: Int, label: String = "seq") -> Data {
        Data(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(label)-\#(seq)"}}"#
                .utf8
        )
    }

    private func extractEventID(from chunk: String) throws -> String {
        let idLine = try #require(chunk.split(separator: "\n").first { $0.hasPrefix("id: ") })
        return String(idLine.dropFirst("id: ".count))
    }

    @Test("Standalone GET SSE stream bounds buffer to maximumBufferedSSEEvents, finishes cleanly, and resumes gap-free")
    func testStandaloneGETSSEStreamBoundedBuffering() async throws {
        let limit = StatefulHTTPServerTransport.maximumBufferedSSEEvents
        let extra = 500
        let total = limit + extra

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: total + 100
        )
        let sessionID = try await initializeSession(transport: transport)

        let getResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let stream) = getResponse.body else {
            Issue.record("Expected .stream response for GET")
            await transport.disconnect()
            return
        }

        // Flood more events than the live buffer holds while the consumer is paused.
        // Slot 0 is the priming event; notifications 0..<(limit - 1) fill the buffer,
        // and notification (limit - 1) detaches and finishes the stalled stream.
        for seq in 0..<total {
            try await transport.send(makeNotification(seq: seq))
        }

        // Without disconnecting the transport, the stalled stream must yield its
        // contiguous buffered prefix and reach clean EOF.
        var initialChunks: [String] = []
        for try await chunk in stream {
            initialChunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let deliveredMessages = limit - 1
        #expect(initialChunks.count == limit)
        #expect(!initialChunks[0].contains("seq-"))
        #expect(initialChunks[1].contains(#""seq-0""#))
        #expect(initialChunks.last?.contains(#""seq-\#(deliveredMessages - 1)""#) == true)

        // Reconnect with the last delivered Last-Event-ID to replay the remaining events gap-free.
        let lastEventID = try extractEventID(from: try #require(initialChunks.last))
        let resumedGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: lastEventID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumedGet.body else {
            Issue.record("Expected .stream response for resumed GET, got \(resumedGet.statusCode)")
            await transport.disconnect()
            return
        }

        await transport.disconnect()

        var resumedChunks: [String] = []
        for try await chunk in resumedStream {
            resumedChunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let expectedRemaining = total - deliveredMessages
        // Remaining notifications followed by the fresh priming event on the open standalone stream.
        #expect(resumedChunks.count == expectedRemaining + 1)
        for offset in 0..<expectedRemaining {
            #expect(resumedChunks[offset].contains(#""seq-\#(deliveredMessages + offset)""#))
        }
        #expect(!resumedChunks[expectedRemaining].contains("seq-"))
    }

    @Test("Request POST SSE stream preserves server-to-client requests and resumes remaining events plus final response")
    func testRequestPOSTSSEStreamBoundedBufferingPreservesRequestsAndFinalResponse() async throws {
        let limit = StatefulHTTPServerTransport.maximumBufferedSSEEvents
        let extra = 500
        let totalNotifications = limit + extra

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: totalNotifications + 100
        )
        let sessionID = try await initializeSession(transport: transport)

        let requestBody = Data(
            #"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"slow"}}"#.utf8
        )
        let postResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.accept: "\(ContentType.json), \(ContentType.sse)",
                    HTTPHeaderName.contentType: ContentType.json,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ],
                body: requestBody
            )
        )
        guard case .stream(let stream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            await transport.disconnect()
            return
        }

        // Send a server-to-client request early in the stream (must NOT be silently evicted).
        let serverPing = Data(#"{"jsonrpc":"2.0","id":99,"method":"ping"}"#.utf8)
        try await transport.send(
            serverPing,
            options: TransportSendOptions(relatedRequestID: .number(42))
        )

        // Flood notifications while the consumer is paused, then send the final response.
        for seq in 0..<totalNotifications {
            try await transport.send(
                makeNotification(seq: seq),
                options: TransportSendOptions(relatedRequestID: .number(42))
            )
        }
        let finalResponse = Data(
            #"{"jsonrpc":"2.0","id":42,"result":{"content":[],"isError":false}}"#.utf8
        )
        try await transport.send(finalResponse)

        // Initial stream delivers contiguous prefix [priming, serverPing, seq-0..<(limit-2)] and finishes cleanly.
        var initialChunks: [String] = []
        for try await chunk in stream {
            initialChunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let deliveredNotifications = limit - 2
        #expect(initialChunks.count == limit)
        #expect(initialChunks[1].contains(#""method":"ping""#))
        #expect(initialChunks[1].contains(#""id":99"#))
        #expect(initialChunks[2].contains(#""seq-0""#))
        #expect(initialChunks.last?.contains(#""seq-\#(deliveredNotifications - 1)""#) == true)

        // Reconnect with Last-Event-ID: stream is now closed (!isOpen), so all remaining
        // notifications plus the final JSON-RPC response replay gap-free and close cleanly.
        let lastEventID = try extractEventID(from: try #require(initialChunks.last))
        let resumed = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: lastEventID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumed.body else {
            Issue.record("Expected .stream response for resumed POST, got \(resumed.statusCode)")
            await transport.disconnect()
            return
        }

        var resumedChunks: [String] = []
        for try await chunk in resumedStream {
            resumedChunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let expectedRemaining = totalNotifications - deliveredNotifications
        #expect(resumedChunks.count == expectedRemaining + 1)
        for offset in 0..<expectedRemaining {
            #expect(resumedChunks[offset].contains(#""seq-\#(deliveredNotifications + offset)""#))
        }
        #expect(resumedChunks.last?.contains(#""id":42"#) == true)
        #expect(resumedChunks.last?.contains(#""result""#) == true)

        await transport.disconnect()
    }

    @Test("Resumed GET SSE stream bounds buffer to maximumBufferedSSEEvents, finishes cleanly, and resumes gap-free")
    func testResumedGETSSEStreamBoundedBuffering() async throws {
        let limit = StatefulHTTPServerTransport.maximumBufferedSSEEvents
        let extra = 500
        let total = limit + extra

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: total + 100
        )
        let sessionID = try await initializeSession(transport: transport)

        // Open initial standalone GET stream to obtain a valid priming event ID.
        let initialGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let initialStream) = initialGet.body else {
            Issue.record("Expected .stream response for initial GET")
            await transport.disconnect()
            return
        }
        var initialIterator = initialStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await initialIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)

        // Resume the standalone stream with Last-Event-ID.
        let resumedGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: primingID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumedGet.body else {
            Issue.record("Expected .stream response for resumed GET, got \(resumedGet.statusCode)")
            await transport.disconnect()
            return
        }

        for seq in 0..<total {
            try await transport.send(makeNotification(seq: seq))
        }

        // Stalled resumed stream delivers contiguous prefix [priming, seq-0..<(limit-1)] and finishes cleanly.
        var chunks: [String] = []
        for try await chunk in resumedStream {
            chunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let deliveredMessages = limit - 1
        #expect(chunks.count == limit)
        #expect(!chunks[0].contains("seq-"))
        #expect(chunks[1].contains(#""seq-0""#))
        #expect(chunks.last?.contains(#""seq-\#(deliveredMessages - 1)""#) == true)

        // Reconnect again with the last delivered ID to receive all remaining events.
        let nextLastEventID = try extractEventID(from: try #require(chunks.last))
        let secondResume = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: nextLastEventID,
                ]
            )
        )
        guard case .stream(let secondStream) = secondResume.body else {
            Issue.record("Expected .stream response for second resumed GET, got \(secondResume.statusCode)")
            await transport.disconnect()
            return
        }

        await transport.disconnect()

        var secondChunks: [String] = []
        for try await chunk in secondStream {
            secondChunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let expectedRemaining = total - deliveredMessages
        #expect(secondChunks.count == expectedRemaining + 1)
        for offset in 0..<expectedRemaining {
            #expect(secondChunks[offset].contains(#""seq-\#(deliveredMessages + offset)""#))
        }
    }

    @Test("Resuming an open stream with >1024 replayed events still caps subsequent live traffic at 1024")
    func testResumedOpenStreamLargeReplayStillCapsLiveTraffic() async throws {
        let limit = StatefulHTTPServerTransport.maximumBufferedSSEEvents
        let replayCount = 1150
        let liveTotal = limit + 200
        let storeCapacity = replayCount + liveTotal + 100
        #expect(replayCount > limit)

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: storeCapacity
        )
        let sessionID = try await initializeSession(transport: transport)

        // Open initial standalone GET stream to get a valid priming event ID.
        let initialGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let initialStream) = initialGet.body else {
            Issue.record("Expected .stream response for initial GET")
            await transport.disconnect()
            return
        }
        var initialIterator = initialStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await initialIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)

        // Store >1024 events for replay.
        for seq in 0..<replayCount {
            try await transport.send(makeNotification(seq: seq, label: "replay"))
        }

        // Resume via Last-Event-ID (open standalone stream).
        let resumedGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: primingID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumedGet.body else {
            Issue.record("Expected .stream response for resumed GET, got \(resumedGet.statusCode)")
            await transport.disconnect()
            return
        }

        // Send >1024 live events BEFORE the consumer drains the resumed stream.
        // Live traffic must still be capped at `limit` (1024), NOT inflated to `replayCount`.
        for seq in 0..<liveTotal {
            try await transport.send(makeNotification(seq: seq, label: "live"))
        }

        // Without disconnecting, draining resumedStream must yield all `replayCount`
        // replayed events followed by exactly `limit` live chunks (1 priming + `limit - 1`
        // live notifications), then clean EOF.
        var chunks: [String] = []
        for try await chunk in resumedStream {
            chunks.append(String(decoding: chunk, as: UTF8.self))
        }

        let deliveredLiveMessages = limit - 1
        #expect(chunks.count == replayCount + limit)
        for seq in 0..<replayCount {
            #expect(chunks[seq].contains(#""replay-\#(seq)""#))
        }
        #expect(!chunks[replayCount].contains("replay-"))
        #expect(!chunks[replayCount].contains("live-"))
        for seq in 0..<deliveredLiveMessages {
            #expect(chunks[replayCount + 1 + seq].contains(#""live-\#(seq)""#))
        }

        // Reconnect with the last delivered live event ID to verify remaining live events replay gap-free.
        let lastLiveID = try extractEventID(from: try #require(chunks.last))
        let tailResume = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: lastLiveID,
                ]
            )
        )
        guard case .stream(let tailStream) = tailResume.body else {
            Issue.record("Expected .stream response for tail resume, got \(tailResume.statusCode)")
            await transport.disconnect()
            return
        }

        let remainingLiveCount = liveTotal - deliveredLiveMessages
        var tailIterator = tailStream.makeAsyncIterator()
        for offset in 0..<remainingLiveCount {
            let chunk = String(decoding: try #require(try await tailIterator.next()), as: UTF8.self)
            #expect(chunk.contains(#""live-\#(deliveredLiveMessages + offset)""#))
        }
        // Read the fresh priming event as well.
        let tailPriming = String(decoding: try #require(try await tailIterator.next()), as: UTF8.self)
        #expect(!tailPriming.contains("live-"))

        // Now verify dropping a resumed open stream mid-replay unregisters
        // the underlying live stream cleanly so a fresh non-resumed GET succeeds (200, not 409).
        do {
            let midReplayResume = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                        HTTPHeaderName.lastEventID: lastLiveID,
                    ]
                )
            )
            guard case .stream(let midReplayStream) = midReplayResume.body else {
                Issue.record("Expected .stream response for mid-replay resume, got \(midReplayResume.statusCode)")
                await transport.disconnect()
                return
            }
            var iterator = midReplayStream.makeAsyncIterator()
            let first = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
            #expect(first.contains(#""live-\#(deliveredLiveMessages)""#))
        }

        // Exiting the scope drops `midReplayStream`, triggering `ReplayCancellationGuard.deinit`,
        // which unregisters the standalone stream; wait for a fresh non-resumed GET to get 200.
        var freshGetStatus = 409
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let freshGet = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    ]
                )
            )
            freshGetStatus = freshGet.statusCode
            if freshGetStatus == 200 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(freshGetStatus == 200)

        await transport.disconnect()
    }

    @Test("ReplayStreamPump streams live events in order after >1024 replay and still enforces 1024 live cap")
    func testReplayStreamPumpLiveStreamingAfterLargeReplayEnforcesLiveCap() async throws {
        let limit = StatefulHTTPServerTransport.maximumBufferedSSEEvents
        let replayCount = limit + 126
        let liveStreamedCount = 5
        let liveOverflowTotal = limit + 100
        let storeCapacity = replayCount + liveStreamedCount + liveOverflowTotal + 100

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: storeCapacity
        )
        let sessionID = try await initializeSession(transport: transport)

        let initialGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let initialStream) = initialGet.body else {
            Issue.record("Expected .stream response for initial GET")
            await transport.disconnect()
            return
        }
        var initialIterator = initialStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await initialIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)

        for seq in 0..<replayCount {
            try await transport.send(makeNotification(seq: seq, label: "replay"))
        }

        let resumedGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: primingID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumedGet.body else {
            Issue.record("Expected .stream response for resumed GET, got \(resumedGet.statusCode)")
            await transport.disconnect()
            return
        }

        let finishedReplay = Locked(false)
        let liveReceived = Locked<[String]>([])
        let overflowChunks = Locked<[String]>([])
        let overflowGate = AsyncStream<Void>.makeStream()

        let consumerTask = Task<Void, any Error> {
            var iterator = resumedStream.makeAsyncIterator()
            for seq in 0..<replayCount {
                let chunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
                #expect(chunk.contains(#""replay-\#(seq)""#))
            }

            // Drain the fresh priming event on the live stream so the buffer is empty.
            let livePriming = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
            #expect(!livePriming.contains("replay-"))
            #expect(!livePriming.contains("live-"))
            finishedReplay.withLock { $0 = true }

            // Actively receive new live events arriving through ReplayStreamPump.
            for seq in 0..<liveStreamedCount {
                let chunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
                #expect(chunk.contains(#""live-\#(seq)""#))
                liveReceived.withLock { $0.append(chunk) }
            }

            // Pause while the producer floods >1024 live events to verify the 1024 live cap.
            var gateIterator = overflowGate.stream.makeAsyncIterator()
            _ = await gateIterator.next()

            while let chunk = try await iterator.next() {
                overflowChunks.withLock { $0.append(String(decoding: chunk, as: UTF8.self)) }
            }
        }
        defer {
            consumerTask.cancel()
            overflowGate.continuation.finish()
        }

        #expect(await eventually { finishedReplay.withLock { $0 } })

        // Send live events one by one while the consumer is awaiting the live iterator.
        for seq in 0..<liveStreamedCount {
            try await transport.send(makeNotification(seq: seq, label: "live"))
            #expect(await eventually { liveReceived.withLock { $0.count } == seq + 1 })
        }

        // Now flood >1024 live events while the consumer is paused; the live buffer
        // must cap at `limit` (1024) and detach cleanly without disconnecting the transport.
        for seq in 0..<liveOverflowTotal {
            try await transport.send(makeNotification(seq: seq, label: "overflow"))
        }

        overflowGate.continuation.yield()
        overflowGate.continuation.finish()
        try await consumerTask.value

        let overflow = overflowChunks.withLock { $0 }
        #expect(overflow.count == limit)
        #expect(overflow.first?.contains(#""overflow-0""#) == true)
        #expect(overflow.last?.contains(#""overflow-\#(limit - 1)""#) == true)

        await transport.disconnect()
    }

    @Test("Cancelling consumer Task mid-replay or while awaiting live events unregisters live stream cleanly")
    func testReplayStreamPumpConsumerTaskCancellationUnregistersLiveStream() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: 500
        )
        let sessionID = try await initializeSession(transport: transport)

        let initialGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let initialStream) = initialGet.body else {
            Issue.record("Expected .stream response for initial GET")
            await transport.disconnect()
            return
        }
        var initialIterator = initialStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await initialIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)

        // 1. Consumer Task cancelled mid-replay while `midReplayStream` remains retained.
        for seq in 0..<100 {
            try await transport.send(makeNotification(seq: seq, label: "mid-replay"))
        }
        let midReplayResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: primingID,
                ]
            )
        )
        guard case .stream(let midReplayStream) = midReplayResponse.body else {
            Issue.record("Expected .stream response for mid-replay GET, got \(midReplayResponse.statusCode)")
            await transport.disconnect()
            return
        }

        // Confirm the resumed stream is registered (a second non-resumed GET returns 409).
        let conflictBeforeMidCancel = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        #expect(conflictBeforeMidCancel.statusCode == 409)

        let receivedFirstReplay = Locked(false)
        let midReplayGate = AsyncStream<Void>.makeStream()
        let midReplayTask = Task<Void, any Error> {
            var count = 0
            for try await chunk in midReplayStream {
                if count == 0 {
                    #expect(String(decoding: chunk, as: UTF8.self).contains(#""mid-replay-0""#))
                    receivedFirstReplay.withLock { $0 = true }
                    var gateIterator = midReplayGate.stream.makeAsyncIterator()
                    _ = await gateIterator.next()
                }
                count += 1
            }
        }
        #expect(await eventually { receivedFirstReplay.withLock { $0 } })
        midReplayTask.cancel()
        midReplayGate.continuation.finish()
        try await midReplayTask.value

        // Even while `midReplayStream` is still retained, Task cancellation must have
        // unregistered the live stream so a fresh non-resumed GET succeeds with 200.
        var midCancelFreshResponse: HTTPResponse?
        let midCancelDeadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < midCancelDeadline {
            let candidate = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    ]
                )
            )
            if candidate.statusCode == 200 {
                midCancelFreshResponse = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        withExtendedLifetime(midReplayStream) {}
        guard let freshAfterMidCancel = midCancelFreshResponse,
            case .stream(let secondInitialStream) = freshAfterMidCancel.body
        else {
            Issue.record("Expected fresh non-resumed GET to succeed (200) after mid-replay Task cancellation")
            await transport.disconnect()
            return
        }
        var secondInitialIterator = secondInitialStream.makeAsyncIterator()
        let secondPriming = String(decoding: try #require(try await secondInitialIterator.next()), as: UTF8.self)
        let secondPrimingID = try extractEventID(from: secondPriming)

        // 2. Consumer Task cancelled while suspended awaiting a live event in ReplayStreamPump.
        let liveReplayCount = 5
        for seq in 0..<liveReplayCount {
            try await transport.send(makeNotification(seq: seq, label: "to-live"))
        }
        let liveAwaitResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: secondPrimingID,
                ]
            )
        )
        guard case .stream(let liveAwaitStream) = liveAwaitResponse.body else {
            Issue.record("Expected .stream response for live-await GET, got \(liveAwaitResponse.statusCode)")
            await transport.disconnect()
            return
        }

        let conflictBeforeLiveCancel = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        #expect(conflictBeforeLiveCancel.statusCode == 409)

        let reachedLiveAwait = Locked(false)
        let liveAwaitTask = Task<Void, any Error> {
            var iterator = liveAwaitStream.makeAsyncIterator()
            for seq in 0..<liveReplayCount {
                let chunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
                #expect(chunk.contains(#""to-live-\#(seq)""#))
            }
            let freshPriming = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
            #expect(!freshPriming.contains("to-live-"))

            // Live buffer is now empty; the next call suspends awaiting a live event.
            reachedLiveAwait.withLock { $0 = true }
            while let _ = try await iterator.next() {}
        }

        #expect(await eventually { reachedLiveAwait.withLock { $0 } })
        await Task.yield()
        liveAwaitTask.cancel()
        try await liveAwaitTask.value

        // Even while `liveAwaitStream` is still retained, Task cancellation must have
        // torn down and unregistered the live stream cleanly.
        var liveCancelFreshStatus = 409
        let liveCancelDeadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < liveCancelDeadline {
            let candidate = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    ]
                )
            )
            liveCancelFreshStatus = candidate.statusCode
            if liveCancelFreshStatus == 200 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        withExtendedLifetime(liveAwaitStream) {}
        #expect(liveCancelFreshStatus == 200)

        await transport.disconnect()
    }

    @Test("Resuming a closed POST request stream with >1024 stored events delivers all events including final response")
    func testResumedClosedPOSTStreamReplaysOver1024EventsIncludingFinalResponse() async throws {
        let notificationCount = 1150
        #expect(notificationCount > StatefulHTTPServerTransport.maximumBufferedSSEEvents)

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: notificationCount + 100
        )
        let sessionID = try await initializeSession(transport: transport)

        let requestBody = Data(
            #"{"jsonrpc":"2.0","id":77,"method":"tools/call","params":{"name":"bulk"}}"#.utf8
        )
        let postResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.accept: "\(ContentType.json), \(ContentType.sse)",
                    HTTPHeaderName.contentType: ContentType.json,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ],
                body: requestBody
            )
        )
        guard case .stream(let postStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            await transport.disconnect()
            return
        }

        // Read the priming event ID, then simulate mid-call disconnect.
        var postIterator = postStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await postIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)
        await transport.closeSSEStream(for: .number(77))

        // While disconnected, emit >1024 notifications and the final JSON-RPC response,
        // closing the request stream (`!isOpen`).
        for seq in 0..<notificationCount {
            try await transport.send(
                makeNotification(seq: seq),
                options: TransportSendOptions(relatedRequestID: .number(77))
            )
        }
        let finalResponse = Data(
            #"{"jsonrpc":"2.0","id":77,"result":{"content":[],"isError":false}}"#.utf8
        )
        try await transport.send(finalResponse)

        // Resume the closed POST stream via Last-Event-ID.
        let resumed = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: primingID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumed.body else {
            Issue.record("Expected .stream response for closed POST resume, got \(resumed.statusCode)")
            await transport.disconnect()
            return
        }

        // Without disconnecting, all notificationCount events plus the final response
        // must arrive in order and the stream must close cleanly.
        var chunks: [String] = []
        for try await chunk in resumedStream {
            chunks.append(String(decoding: chunk, as: UTF8.self))
        }

        #expect(chunks.count == notificationCount + 1)
        for seq in 0..<notificationCount {
            #expect(chunks[seq].contains(#""seq-\#(seq)""#))
        }
        #expect(chunks.last?.contains(#""id":77"#) == true)
        #expect(chunks.last?.contains(#""result""#) == true)

        await transport.disconnect()
    }

    @Test("Overflowing an open POST stream clears httpRequest(for:) and resumes live traffic through final response")
    func testOpenPOSTStreamOverflowClearsHTTPRequestAndResumesLiveThroughFinalResponse() async throws {
        let limit = StatefulHTTPServerTransport.maximumBufferedSSEEvents
        let preOverflowNotifications = limit + 200
        let liveNotifications = 5
        let requestID: ID = .number(88)

        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: preOverflowNotifications + liveNotifications + 100
        )
        let sessionID = try await initializeSession(transport: transport)

        let requestBody = Data(
            #"{"jsonrpc":"2.0","id":88,"method":"tools/call","params":{"name":"streaming"}}"#.utf8
        )
        let postResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.accept: "\(ContentType.json), \(ContentType.sse)",
                    HTTPHeaderName.contentType: ContentType.json,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ],
                body: requestBody
            )
        )
        guard case .stream(let initialStream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            await transport.disconnect()
            return
        }

        // Before overflow, the in-flight HTTP request context is still registered.
        #expect(await transport.httpRequest(for: requestID) != nil)

        // Overflow the live POST stream BEFORE the final JSON-RPC response is sent.
        for seq in 0..<preOverflowNotifications {
            try await transport.send(
                makeNotification(seq: seq, label: "pre"),
                options: TransportSendOptions(relatedRequestID: requestID)
            )
        }

        // detachSSEStream clears httpRequestContexts immediately while the request remains open.
        #expect(await transport.httpRequest(for: requestID) == nil)

        // Without disconnecting, drain the initial stream's contiguous prefix [priming, pre-0..<(limit-1)].
        var initialChunks: [String] = []
        for try await chunk in initialStream {
            initialChunks.append(String(decoding: chunk, as: UTF8.self))
        }
        let deliveredPre = limit - 1
        #expect(initialChunks.count == limit)
        #expect(!initialChunks[0].contains("pre-"))
        #expect(initialChunks[1].contains(#""pre-0""#))
        #expect(initialChunks.last?.contains(#""pre-\#(deliveredPre - 1)""#) == true)

        // Reconnect with Last-Event-ID while request 88 is still open.
        let lastEventID = try extractEventID(from: try #require(initialChunks.last))
        let resumed = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: lastEventID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumed.body else {
            Issue.record("Expected .stream response for open POST resume, got \(resumed.statusCode)")
            await transport.disconnect()
            return
        }

        let expectedReplayedPre = preOverflowNotifications - deliveredPre
        let finishedReplay = Locked(false)
        let receivedLiveCount = Locked(0)

        let consumerTask = Task<String, any Error> {
            var iterator = resumedStream.makeAsyncIterator()
            for offset in 0..<expectedReplayedPre {
                let chunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
                #expect(chunk.contains(#""pre-\#(deliveredPre + offset)""#))
            }

            // Fresh priming event on the open resumed request stream.
            let primingChunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
            #expect(!primingChunk.contains("pre-"))
            #expect(!primingChunk.contains("live-"))
            finishedReplay.withLock { $0 = true }

            // Subsequent live notifications arrive through ReplayStreamPump in order.
            for seq in 0..<liveNotifications {
                let chunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
                #expect(chunk.contains(#""live-\#(seq)""#))
                receivedLiveCount.withLock { $0 += 1 }
            }

            // Final JSON-RPC response arrives and closes the stream cleanly (EOF).
            let responseChunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
            let eof = try await iterator.next()
            #expect(eof == nil)
            return responseChunk
        }

        #expect(await eventually { finishedReplay.withLock { $0 } })

        for seq in 0..<liveNotifications {
            try await transport.send(
                makeNotification(seq: seq, label: "live"),
                options: TransportSendOptions(relatedRequestID: requestID)
            )
            #expect(await eventually { receivedLiveCount.withLock { $0 } == seq + 1 })
        }

        let finalResponse = Data(
            #"{"jsonrpc":"2.0","id":88,"result":{"content":[],"isError":false}}"#.utf8
        )
        try await transport.send(finalResponse)

        let responseChunk = try await consumerTask.value
        #expect(responseChunk.contains(#""id":88"#))
        #expect(responseChunk.contains(#""result""#))

        await transport.disconnect()
    }

    @Test("Cancelling or dropping a superseded resumed stream mid-replay does not unregister its replacement")
    func testSupersededResumedStreamCancellationDoesNotUnregisterReplacementStream() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: 500
        )
        let sessionID = try await initializeSession(transport: transport)

        let initialGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let initialStream) = initialGet.body else {
            Issue.record("Expected .stream response for initial GET")
            await transport.disconnect()
            return
        }
        var initialIterator = initialStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await initialIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)

        let replayCount = 20
        for seq in 0..<replayCount {
            try await transport.send(makeNotification(seq: seq, label: "seed"))
        }

        // 1. Open a first resumed stream with pending replay events and pause it mid-replay,
        // then supersede it with a second and third resumption so both superseded streams
        // fire `streamDisconnected` with older generations (via consumer Task cancellation in
        // `ReplayStreamPump.next()` for `firstStream`, and `ReplayCancellationGuard.deinit`
        // for `secondStream`).
        let disconnectsBefore = await transport.streamDisconnectedCallCount
        let thirdResume: HTTPResponse
        do {
            let firstResume = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                        HTTPHeaderName.lastEventID: primingID,
                    ]
                )
            )
            guard case .stream(let firstStream) = firstResume.body else {
                Issue.record("Expected .stream response for first resumed GET, got \(firstResume.statusCode)")
                await transport.disconnect()
                return
            }

            let firstReadStarted = Locked(false)
            let firstGate = AsyncStream<Void>.makeStream()
            let firstTask = Task<Void, any Error> {
                var iterator = firstStream.makeAsyncIterator()
                let firstChunk = String(decoding: try #require(try await iterator.next()), as: UTF8.self)
                #expect(firstChunk.contains(#""seed-0""#))
                firstReadStarted.withLock { $0 = true }
                var gateIterator = firstGate.stream.makeAsyncIterator()
                _ = await gateIterator.next()
                while let _ = try await iterator.next() {}
            }
            #expect(await eventually { firstReadStarted.withLock { $0 } })

            let secondResume = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                        HTTPHeaderName.lastEventID: primingID,
                    ]
                )
            )
            guard case .stream(let secondStream) = secondResume.body else {
                Issue.record("Expected .stream response for second resumed GET, got \(secondResume.statusCode)")
                firstTask.cancel()
                firstGate.continuation.finish()
                await transport.disconnect()
                return
            }

            // Cancel the first stream's consumer Task mid-replay while the second stream is active.
            firstTask.cancel()
            firstGate.continuation.finish()
            try await firstTask.value

            // Read one replay event on secondStream so it is paused mid-replay, then
            // supersede it with thirdResume and drop it on scope exit.
            var secondIterator = secondStream.makeAsyncIterator()
            let secondFirst = String(decoding: try #require(try await secondIterator.next()), as: UTF8.self)
            #expect(secondFirst.contains(#""seed-0""#))

            thirdResume = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                        HTTPHeaderName.lastEventID: primingID,
                    ]
                )
            )
        }
        // `firstStream` already triggered `onCancel` via consumer Task cancellation in
        // `ReplayStreamPump.next()`; exiting the `do` block drops `secondStream` mid-replay,
        // firing its `ReplayCancellationGuard.deinit` with its superseded generation.
        guard case .stream(let activeStream) = thirdResume.body else {
            Issue.record("Expected .stream response for third resumed GET, got \(thirdResume.statusCode)")
            await transport.disconnect()
            return
        }

        // Wait deterministically for both superseded streams' streamDisconnected tasks to run.
        #expect(await eventually { await transport.streamDisconnectedCallCount >= disconnectsBefore + 2 })

        // A fresh non-resumed GET must still get 409 Conflict: neither superseded stream's
        // onCancel may unregister the active replacement stream.
        let conflictResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        #expect(conflictResponse.statusCode == 409)

        // Drain the replayed events + priming event from the replacement stream and verify
        // subsequent live events still arrive on it.
        var activeIterator = activeStream.makeAsyncIterator()
        for seq in 0..<replayCount {
            let chunk = String(decoding: try #require(try await activeIterator.next()), as: UTF8.self)
            #expect(chunk.contains(#""seed-\#(seq)""#))
        }
        let activePriming = String(decoding: try #require(try await activeIterator.next()), as: UTF8.self)
        #expect(!activePriming.contains("seed-"))

        for seq in 0..<3 {
            try await transport.send(makeNotification(seq: seq, label: "after-supersede"))
            let liveChunk = String(decoding: try #require(try await activeIterator.next()), as: UTF8.self)
            #expect(liveChunk.contains(#""after-supersede-\#(seq)""#))
        }

        // Confirm once more after live delivery that a fresh non-resumed GET still gets 409.
        let stillConflicting = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        #expect(stillConflicting.statusCode == 409)

        await transport.disconnect()
    }

    @Test("Cancelling consumer task on ReplayStreamPump during live wait unregisters stream even while stream reference is retained")
    func testReplayStreamPumpCancellationWhileRetainedUnregistersLiveStream() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: nil)
        let sessionID = try await initializeSession(transport: transport)

        let initialGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let initialStream) = initialGet.body else {
            Issue.record("Expected initial SSE stream")
            return
        }
        var initialIterator = initialStream.makeAsyncIterator()
        let priming = String(decoding: try #require(try await initialIterator.next()), as: UTF8.self)
        let primingID = try extractEventID(from: priming)
        for seq in 0..<3 {
            try await transport.send(makeNotification(seq: seq, label: "retained-replay"))
        }

        let resumedResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: primingID,
                ]
            )
        )
        #expect(resumedResponse.statusCode == 200)
        guard case .stream(let retainedStream) = resumedResponse.body else {
            Issue.record("Expected resumed SSE stream")
            return
        }

        // Drain the 3 replayed events + 1 live priming event, then park on liveIterator.next().
        let receivedCount = Locked(0)
        let consumer = Task<Void, any Error> {
            for try await _ in retainedStream {
                receivedCount.withLock { $0 += 1 }
            }
        }
        defer { consumer.cancel() }

        #expect(await eventually { receivedCount.withLock { $0 == 4 } })
        consumer.cancel()
        _ = try? await consumer.value

        // Even while `retainedStream` is still held in scope, cancelling the consumer parked on
        // the live iterator triggers `withTaskCancellationHandler`'s `onCancel` -> `streamDisconnected`.
        let freshGET = await eventually {
            let response = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    ]
                )
            )
            return response.statusCode == 200
        }
        #expect(freshGET)
        withExtendedLifetime(retainedStream) {}

        await transport.disconnect()
    }

    @Test("StatelessHTTPServerTransport clamps extreme keepAliveInterval without trapping")
    func testStatelessKeepAliveClampsExtremeDurationWithoutTrapping() async throws {
        let transport = StatelessHTTPServerTransport(keepAliveInterval: .seconds(Int64.max))
        let server = Server(
            info: .init(name: "extreme-ka", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let listenBody = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                .utf8
        )
        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.host: "localhost",
                    HTTPHeaderName.contentType: ContentType.json,
                    HTTPHeaderName.accept: "\(ContentType.json), \(ContentType.sse)",
                    HTTPHeaderName.protocolVersion: Version.v2026_07_28,
                    HTTPHeaderName.mcpMethod: "subscriptions/listen",
                ],
                body: listenBody
            )
        )
        #expect(response.statusCode == 200)
        guard case .stream(let sse) = response.body else {
            Issue.record("Expected SSE stream")
            return
        }
        var iterator = sse.makeAsyncIterator()
        let ack = try #require(try await iterator.next())
        #expect(String(decoding: ack, as: UTF8.self).contains("acknowledged"))
        await server.stop()
    }

    private func makeLargeNotification(seq: Int, payloadSize: Int) -> Data {
        let padding = String(repeating: "x", count: payloadSize)
        return Data(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"large-\#(seq)-\#(padding)"}}"#
                .utf8
        )
    }

    @Test("Standalone GET SSE stream enforces live byte cap below event-count cap and resumes gap-free")
    func testStandaloneGETSSEStreamByteCapOverflowAndResumption() async throws {
        let byteCap = 4096
        let total = 16
        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: total + 100,
            eventStoreByteCapacity: 1 << 20
        )
        await transport.setMaximumBufferedSSEBytes(byteCap)
        let sessionID = try await initializeSession(transport: transport)

        let getResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let stream) = getResponse.body else {
            Issue.record("Expected .stream response for GET")
            await transport.disconnect()
            return
        }

        // Send 16 x ~1 KiB events (< 1024 count cap, > 4 KiB byte cap) while consumer is paused.
        for seq in 0..<total {
            try await transport.send(makeLargeNotification(seq: seq, payloadSize: 900))
        }

        // Stalled stream must have detached on the byte cap and yield a contiguous prefix <= byteCap.
        var initialChunks: [Data] = []
        for try await chunk in stream {
            initialChunks.append(chunk)
        }
        let initialBytes = initialChunks.reduce(0) { $0 + $1.count }
        #expect(initialBytes <= byteCap)
        // Slot 0 is the priming event; at least one message must have fit before detaching.
        #expect(initialChunks.count >= 2)
        #expect(initialChunks.count < total + 1)
        let deliveredMessages = initialChunks.count - 1
        for seq in 0..<deliveredMessages {
            #expect(String(decoding: initialChunks[seq + 1], as: UTF8.self).contains(#""large-\#(seq)-"#))
        }

        // Reconnect with Last-Event-ID and verify all remaining events replay gap-free.
        let lastEventID = try extractEventID(from: String(decoding: try #require(initialChunks.last), as: UTF8.self))
        let resumedGet = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: lastEventID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumedGet.body else {
            Issue.record("Expected .stream response for resumed GET, got \(resumedGet.statusCode)")
            await transport.disconnect()
            return
        }

        await transport.disconnect()

        var resumedChunks: [String] = []
        for try await chunk in resumedStream {
            resumedChunks.append(String(decoding: chunk, as: UTF8.self))
        }
        let expectedRemaining = total - deliveredMessages
        #expect(resumedChunks.count == expectedRemaining + 1)
        for offset in 0..<expectedRemaining {
            #expect(resumedChunks[offset].contains(#""large-\#(deliveredMessages + offset)-"#))
        }
    }

    @Test("Request POST SSE stream enforces live byte cap and replays remaining notifications plus final response")
    func testRequestPOSTSSEStreamByteCapOverflowAndResumption() async throws {
        let byteCap = 4096
        let totalNotifications = 12
        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: totalNotifications + 100,
            eventStoreByteCapacity: 1 << 20
        )
        await transport.setMaximumBufferedSSEBytes(byteCap)
        let sessionID = try await initializeSession(transport: transport)

        let postResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    HTTPHeaderName.accept: "\(ContentType.json), \(ContentType.sse)",
                    HTTPHeaderName.contentType: ContentType.json,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ],
                body: Data(#"{"jsonrpc":"2.0","id":77,"method":"tools/call","params":{"name":"big"}}"#.utf8)
            )
        )
        guard case .stream(let stream) = postResponse.body else {
            Issue.record("Expected .stream response for POST")
            await transport.disconnect()
            return
        }

        for seq in 0..<totalNotifications {
            try await transport.send(
                makeLargeNotification(seq: seq, payloadSize: 900),
                options: TransportSendOptions(relatedRequestID: .number(77))
            )
        }
        let finalResponse = Data(
            #"{"jsonrpc":"2.0","id":77,"result":{"content":[{"type":"text","text":"final-byte-cap"}]}}"#.utf8
        )
        try await transport.send(finalResponse)

        var initialChunks: [Data] = []
        for try await chunk in stream {
            initialChunks.append(chunk)
        }
        let initialBytes = initialChunks.reduce(0) { $0 + $1.count }
        #expect(initialBytes <= byteCap)
        #expect(initialChunks.count >= 2)
        let deliveredMessages = initialChunks.count - 1
        #expect(deliveredMessages < totalNotifications)

        let lastEventID = try extractEventID(from: String(decoding: try #require(initialChunks.last), as: UTF8.self))
        let resumed = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    HTTPHeaderName.lastEventID: lastEventID,
                ]
            )
        )
        guard case .stream(let resumedStream) = resumed.body else {
            Issue.record("Expected .stream response for resumed POST, got \(resumed.statusCode)")
            await transport.disconnect()
            return
        }

        var resumedChunks: [String] = []
        for try await chunk in resumedStream {
            resumedChunks.append(String(decoding: chunk, as: UTF8.self))
        }
        let expectedRemaining = totalNotifications - deliveredMessages
        #expect(resumedChunks.count == expectedRemaining + 1)
        for offset in 0..<expectedRemaining {
            #expect(resumedChunks[offset].contains(#""large-\#(deliveredMessages + offset)-"#))
        }
        #expect(resumedChunks.last?.contains("final-byte-cap") == true)
        await transport.disconnect()
    }

    @Test("Oversized single SSE event succeeds on empty buffer and replays via Last-Event-ID on primed stream")
    func testOversizedSingleSSEEventDeliveryAndPrimedResumption() async throws {
        // 1. Once the priming event is drained so the buffer is empty, an empty buffer accepts
        // a single oversized event (> byteCap) without detaching; a second queued event detaches.
        do {
            let transport = StatefulHTTPServerTransport(
                validators: [],
                keepAliveInterval: nil,
                eventStoreCapacity: 16,
                eventStoreByteCapacity: 1 << 20
            )
            await transport.setMaximumBufferedSSEBytes(1024)
            let sessionID = try await initializeSession(transport: transport)

            let getResponse = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    ]
                )
            )
            guard case .stream(let stream) = getResponse.body else {
                Issue.record("Expected .stream response for GET")
                await transport.disconnect()
                return
            }

            // Drain the priming event so the live buffer is empty before the oversized event arrives.
            var iterator = stream.makeAsyncIterator()
            let priming = try #require(try await iterator.next())
            #expect(!String(decoding: priming, as: UTF8.self).contains("large-0-"))

            // First event (4 KiB > 1 KiB cap) enters empty buffer; second event detaches.
            try await transport.send(makeLargeNotification(seq: 0, payloadSize: 4096))
            try await transport.send(makeNotification(seq: 1))

            var chunks: [String] = []
            while let chunk = try await iterator.next() {
                chunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(chunks.count == 1)
            #expect(chunks[0].contains(#""large-0-"#))
            await transport.disconnect()
        }

        // 2. With a priming event (2025-11-25) already buffered in slot 0, the first real data
        // event is still accepted (even when > byteCap) so a valid large single response is never
        // detached by priming/SSE framing overhead. A second queued data event then detaches
        // cleanly and replays via Last-Event-ID.
        do {
            let transport = StatefulHTTPServerTransport(
                validators: [],
                keepAliveInterval: nil,
                eventStoreCapacity: 16,
                eventStoreByteCapacity: 1 << 20
            )
            await transport.setMaximumBufferedSSEBytes(1024)
            let sessionID = try await initializeSession(transport: transport)

            let getResponse = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                    ]
                )
            )
            guard case .stream(let stream) = getResponse.body else {
                Issue.record("Expected .stream response for primed GET")
                await transport.disconnect()
                return
            }

            try await transport.send(makeLargeNotification(seq: 0, payloadSize: 4096))
            try await transport.send(makeNotification(seq: 1))

            var initialChunks: [String] = []
            for try await chunk in stream {
                initialChunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(initialChunks.count == 2)
            #expect(!initialChunks[0].contains("large-0-"))
            #expect(initialChunks[1].contains(#""large-0-"#))

            let lastEventID = try extractEventID(from: initialChunks[1])
            let resumed = await transport.handleRequest(
                HTTPRequest(
                    method: "GET",
                    headers: [
                        HTTPHeaderName.accept: ContentType.sse,
                        HTTPHeaderName.sessionID: sessionID,
                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                        HTTPHeaderName.lastEventID: lastEventID,
                    ]
                )
            )
            guard case .stream(let resumedStream) = resumed.body else {
                Issue.record("Expected .stream response for resumed GET")
                await transport.disconnect()
                return
            }
            await transport.disconnect()

            var resumedChunks: [String] = []
            for try await chunk in resumedStream {
                resumedChunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(resumedChunks.count == 2)
            #expect(resumedChunks[0].contains(#""seq-1""#))
        }
    }

    @Test("Draining SSE consumer stays connected across total volume exceeding live byte cap")
    func testDrainingSSEConsumerExceedingByteCapStaysOpen() async throws {
        let byteCap = 2400
        let total = 16
        let transport = StatefulHTTPServerTransport(
            validators: [],
            keepAliveInterval: nil,
            eventStoreCapacity: total + 100,
            eventStoreByteCapacity: 1 << 20
        )
        await transport.setMaximumBufferedSSEBytes(byteCap)
        let sessionID = try await initializeSession(transport: transport)

        let getResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    HTTPHeaderName.accept: ContentType.sse,
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: Version.latestHandshake,
                ]
            )
        )
        guard case .stream(let stream) = getResponse.body else {
            Issue.record("Expected .stream response for GET")
            await transport.disconnect()
            return
        }

        var iterator = stream.makeAsyncIterator()
        // Drain the priming event first.
        let priming = try #require(try await iterator.next())
        #expect(!String(decoding: priming, as: UTF8.self).contains("large-"))

        // Use a sliding window of 2 buffered events (~2 KiB <= 2400 B byteCap): every send for
        // seq >= 1 runs with `state.count == 1 > 0`, which directly exercises `bufferedBytes`
        // subtraction on pop (without decrementing `bufferedBytes`, seq == 2 would detach).
        var totalBytesReceived = 0
        try await transport.send(makeLargeNotification(seq: 0, payloadSize: 900))
        for seq in 1..<total {
            try await transport.send(makeLargeNotification(seq: seq, payloadSize: 900))
            let chunk = try #require(try await iterator.next())
            totalBytesReceived += chunk.count
            #expect(String(decoding: chunk, as: UTF8.self).contains(#""large-\#(seq - 1)-"#))
        }
        let lastChunk = try #require(try await iterator.next())
        totalBytesReceived += lastChunk.count
        #expect(String(decoding: lastChunk, as: UTF8.self).contains(#""large-\#(total - 1)-"#))
        #expect(totalBytesReceived > byteCap * 4)

        await transport.disconnect()
        #expect(try await iterator.next() == nil)
    }

    @Test("StatelessHTTPServerTransport enforces live SSE byte cap, evicts oldest notifications, and preserves response")
    func testStatelessSSEByteCapEvictsOldestAndPreservesResponse() async throws {
        let byteCap = 2400
        let total = 16
        let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
        await transport.setOutgoingByteCapacity(byteCap)
        try await transport.connect()
        defer { Task { await transport.disconnect() } }

        let requestBody = Data(
            #"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"stream"}}"#.utf8)
        let pending = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(
                    body: requestBody,
                    accept: "\(ContentType.json), \(ContentType.sse)"
                )
            )
        }
        let internalID = try await nextServerRequestID(transport)

        // Send first notification to open SSE stream.
        try await transport.send(
            makeLargeNotification(seq: 0, payloadSize: 900),
            options: TransportSendOptions(relatedRequestID: .string(internalID))
        )
        let httpResponse = await pending.value
        guard case .stream(let stream) = httpResponse.body else {
            Issue.record("Expected SSE stream, got status \(httpResponse.statusCode)")
            return
        }

        // Flood 15 more ~1 KiB notifications (< 1024 count cap, > 6x byte cap) while consumer is paused.
        for seq in 1..<total {
            try await transport.send(
                makeLargeNotification(seq: seq, payloadSize: 900),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
        }
        let finalResponse = Data(
            #"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"final-stateless-byte-cap"}]}}"#
                .utf8)
        try await transport.send(finalResponse)

        var chunks: [Data] = []
        for try await chunk in stream {
            chunks.append(chunk)
        }
        // Terminal response is always last and never dropped.
        let lastText = String(decoding: try #require(chunks.last), as: UTF8.self)
        #expect(lastText.contains("final-stateless-byte-cap"))

        // Buffered notifications stayed within byteCap and kept the newest suffix.
        let notificationChunks = chunks.dropLast()
        let notificationBytes = notificationChunks.reduce(0) { $0 + $1.count }
        #expect(!notificationChunks.isEmpty)
        #expect(notificationChunks.count < total)
        #expect(notificationBytes <= byteCap)
        let decodedNotifications = notificationChunks.map { String(decoding: $0, as: UTF8.self) }
        #expect(!decodedNotifications.contains { $0.contains(#""large-0-"#) })
        #expect(decodedNotifications.last?.contains(#""large-\#(total - 1)-"#) == true)
    }

    @Test("StatelessHTTPServerTransport handles oversized single notification, oversized response, and consumer cancel")
    func testStatelessSSEOversizedAndCancelBehavior() async throws {
        // 1. Two oversized notifications while paused evict the older one; an oversized final
        //    response appends after the surviving notification and delivers intact without
        //    evicting it.
        do {
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
            await transport.setOutgoingByteCapacity(1024)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let pending = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"oversized"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let internalID = try await nextServerRequestID(transport)

            try await transport.send(
                makeLargeNotification(seq: 0, payloadSize: 4096),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            let response = await pending.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream")
                return
            }
            try await transport.send(
                makeLargeNotification(seq: 1, payloadSize: 4096),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            let bigResult = String(repeating: "r", count: 4096)
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"\#(bigResult)"}]}}"#.utf8)
            )

            var chunks: [String] = []
            for try await chunk in stream {
                chunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(chunks.count == 2)
            #expect(chunks[0].contains("large-1-"))
            #expect(!chunks[0].contains("large-0-"))
            #expect(chunks[1].contains(bigResult))
        }

        // 2. Breaking out of the SSE stream and dropping it invokes abandon() and sends
        //    notifications/cancelled to the server.
        do {
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            var incoming = await transport.receive().makeAsyncIterator()
            let internalID: String
            do {
                let pending = Task {
                    await transport.handleRequest(
                        makeStatelessPOSTRequest(
                            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"abandon"}}"#.utf8),
                            accept: "\(ContentType.json), \(ContentType.sse)"
                        )
                    )
                }
                let reqData = try #require(try await incoming.next())
                let reqJSON = try JSONSerialization.jsonObject(with: reqData) as? [String: Any]
                internalID = try #require(reqJSON?["id"] as? String)

                try await transport.send(
                    makeNotification(seq: 0),
                    options: TransportSendOptions(relatedRequestID: .string(internalID))
                )
                let response = await pending.value
                guard case .stream(let stream) = response.body else {
                    Issue.record("Expected SSE stream")
                    return
                }
                for try await chunk in stream {
                    #expect(String(decoding: chunk, as: UTF8.self).contains(#""seq-0""#))
                    break
                }
            }

            let cancelData = try #require(try await incoming.next())
            let cancelText = String(decoding: cancelData, as: UTF8.self)
            #expect(cancelText.contains("notifications/cancelled"))
            #expect(cancelText.contains(internalID))
        }
    }

    @Test("StatelessHTTPServerTransport disconnect() wakes actively suspended SSE waiter with connectionClosed")
    func testStatelessDisconnectWakesSuspendedSSEWaiterWithConnectionClosed() async throws {
        let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
        try await transport.connect()

        let pending = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(
                    body: Data(#"{"jsonrpc":"2.0","id":"wait-disc","method":"tools/call","params":{"name":"slow"}}"#.utf8),
                    accept: "\(ContentType.json), \(ContentType.sse)"
                )
            )
        }
        let internalID = try await nextServerRequestID(transport)

        try await transport.send(
            makeNotification(seq: 0),
            options: TransportSendOptions(relatedRequestID: .string(internalID))
        )
        let response = await pending.value
        guard case .stream(let stream) = response.body else {
            Issue.record("Expected SSE stream")
            await transport.disconnect()
            return
        }

        var iterator = stream.makeAsyncIterator()
        let first = try #require(try await iterator.next())
        #expect(String(decoding: first, as: UTF8.self).contains(#""seq-0""#))

        let waiterTask = Task<Data?, any Error> {
            try await iterator.next()
        }
        // Wait deterministically until the consumer continuation is installed in `state.sseWaiter`.
        #expect(await eventually { await transport.hasSuspendedSSEWaiter })

        await transport.disconnect()

        let result = await outcome(within: .seconds(30)) {
            try await waiterTask.value
        }
        #expect(!result.didTimeOut)
        #expect(result.mcpError == .connectionClosed)
    }

    @Test("StatelessHTTPServerTransport paused consumer with fast keepAliveInterval loses no notifications or response")
    func testStatelessPausedConsumerWithFastKeepAlivePreservesNotificationsAndResponse() async throws {
        let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(5))
        try await transport.connect()
        defer { Task { await transport.disconnect() } }

        var incoming = await transport.receive().makeAsyncIterator()

        // Stream A: paused consumer whose notifications must not be evicted by keep-alives.
        let pendingA = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(
                    body: Data(#"{"jsonrpc":"2.0","id":"ka-paused","method":"tools/call","params":{"name":"work"}}"#.utf8),
                    accept: "\(ContentType.json), \(ContentType.sse)"
                )
            )
        }
        let reqAData = try #require(try await incoming.next())
        let idA = try #require((try JSONSerialization.jsonObject(with: reqAData) as? [String: Any])?["id"] as? String)
        try await transport.send(
            makeNotification(seq: 0),
            options: TransportSendOptions(relatedRequestID: .string(idA))
        )
        let responseA = await pendingA.value
        guard case .stream(let streamA) = responseA.body else {
            Issue.record("Expected SSE stream A")
            return
        }

        // Stream B: active idle consumer on the same transport used to wait deterministically
        // for multiple keep-alive ticks without a fixed Task.sleep.
        let pendingB = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(
                    body: Data(#"{"jsonrpc":"2.0","id":"ka-idle","method":"tools/call","params":{"name":"idle"}}"#.utf8),
                    accept: "\(ContentType.json), \(ContentType.sse)"
                )
            )
        }
        let reqBData = try #require(try await incoming.next())
        let idB = try #require((try JSONSerialization.jsonObject(with: reqBData) as? [String: Any])?["id"] as? String)
        try await transport.send(
            makeNotification(seq: 0),
            options: TransportSendOptions(relatedRequestID: .string(idB))
        )
        let responseB = await pendingB.value
        guard case .stream(let streamB) = responseB.body else {
            Issue.record("Expected SSE stream B")
            return
        }

        var iterB = streamB.makeAsyncIterator()
        _ = try #require(try await iterB.next())
        for _ in 0..<3 {
            let ka = try #require(try await iterB.next())
            #expect(ka == StatelessHTTPServerTransport.keepAliveComment)
        }
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":"\#(idB)","result":{"content":[]}}"#.utf8)
        )

        // Now send more notifications + response on paused Stream A and verify none were lost.
        for seq in 1..<6 {
            try await transport.send(
                makeNotification(seq: seq),
                options: TransportSendOptions(relatedRequestID: .string(idA))
            )
        }
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":"\#(idA)","result":{"content":[{"type":"text","text":"ka-ok"}]}}"#.utf8)
        )

        var chunksA: [String] = []
        for try await chunk in streamA {
            chunksA.append(String(decoding: chunk, as: UTF8.self))
        }
        #expect(chunksA.count == 7)
        for seq in 0..<6 {
            #expect(chunksA[seq].contains(#""seq-\#(seq)""#))
        }
        #expect(chunksA.last?.contains("ka-ok") == true)
        #expect(!chunksA.contains { $0.contains("keep-alive") })
    }

    @Test("StatelessHTTPServerTransport rate-limits drop warnings with sanitized requestID and logs end-of-exchange summary")
    func testStatelessDropWarningRateLimitedWithSanitizedRequestIDAndSummary() async throws {
        let logHandler = CapturingLogHandler()
        let logger = Logger(label: "mcp.test.stateless.drops") { _ in logHandler }
        let byteCap = 2400
        let total = 16
        let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil, logger: logger)
        await transport.setOutgoingByteCapacity(byteCap)
        try await transport.connect()
        defer { Task { await transport.disconnect() } }

        // Client ID with embedded CR/LF to verify header/log sanitization.
        let rawBody = Data(
            #"{"jsonrpc":"2.0","id":"req-1\r\nforged: 1","method":"tools/call","params":{"name":"flood"}}"#.utf8
        )
        let pending = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(
                    body: rawBody,
                    accept: "\(ContentType.json), \(ContentType.sse)"
                )
            )
        }
        let internalID = try await nextServerRequestID(transport)

        try await transport.send(
            makeLargeNotification(seq: 0, payloadSize: 900),
            options: TransportSendOptions(relatedRequestID: .string(internalID))
        )
        let response = await pending.value
        guard case .stream(let stream) = response.body else {
            Issue.record("Expected SSE stream")
            return
        }

        for seq in 1..<total {
            try await transport.send(
                makeLargeNotification(seq: seq, payloadSize: 900),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
        }
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"done"}]}}"#.utf8)
        )

        var chunks: [Data] = []
        for try await chunk in stream {
            chunks.append(chunk)
        }
        let keptNotifications = chunks.count - 1
        let expectedDropped = total - keptNotifications
        #expect(expectedDropped > 1)

        let initialWarnings = logHandler.entries.filter {
            $0.message.contains("Dropping buffered SSE notifications")
        }
        let summaryWarnings = logHandler.entries.filter {
            $0.message.contains("Dropped buffered SSE notifications")
        }
        #expect(initialWarnings.count == 1)
        #expect(summaryWarnings.count == 1)

        let initialID = initialWarnings.first?.metadata["requestID"]?.description ?? ""
        #expect(!initialID.isEmpty)
        #expect(!initialID.contains("\r") && !initialID.contains("\n"))
        #expect(
            initialWarnings.first?.metadata["capacity"]?.description
                == "\(StatelessHTTPServerTransport.maximumBufferedMessages)"
        )
        #expect(initialWarnings.first?.metadata["byteCapacity"]?.description == "\(byteCap)")

        let summaryID = summaryWarnings.first?.metadata["requestID"]?.description ?? ""
        #expect(summaryID == initialID)
        #expect(summaryWarnings.first?.metadata["droppedCount"]?.description == "\(expectedDropped)")
    }

    @Test("StatelessHTTPServerTransport suppresses summary for single drop and flushes on abandon, cancel, and disconnect")
    func testStatelessDropSummarySingleDropAndAlternativeExits() async throws {
        // 1. Single-drop exchange: emits initial warning only, no duplicate summary warning.
        do {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.stateless.drops.single") { _ in logHandler }
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil, logger: logger)
            await transport.setOutgoingByteCapacity(1800)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let pending = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":"single-1","method":"tools/call","params":{"name":"flood"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let internalID = try await nextServerRequestID(transport)

            // Two 900-byte notifications (~980 bytes SSE-formatted each) exceed 1800 bytes by exactly 1 drop.
            try await transport.send(
                makeLargeNotification(seq: 0, payloadSize: 900),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            let response = await pending.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream")
                return
            }
            try await transport.send(
                makeLargeNotification(seq: 1, payloadSize: 900),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"ok"}]}}"#.utf8)
            )
            var chunks: [Data] = []
            for try await chunk in stream { chunks.append(chunk) }
            #expect(chunks.count == 2) // 1 kept notification + 1 response => droppedCount == 1

            let initialWarnings = logHandler.entries.filter {
                $0.message.contains("Dropping buffered SSE notifications")
            }
            let summaryWarnings = logHandler.entries.filter {
                $0.message.contains("Dropped buffered SSE notifications")
            }
            #expect(initialWarnings.count == 1)
            #expect(summaryWarnings.isEmpty)
        }

        // 2. Non-deliverResponse exit paths (abandon via consumer cancel, cancellation via
        //    notifications/cancelled, and terminate via transport.disconnect) each flush the summary.
        enum ExitMode { case abandon, cancellation, terminate }
        for mode in [ExitMode.abandon, .cancellation, .terminate] {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.stateless.drops.\(mode)") { _ in logHandler }
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil, logger: logger)
            await transport.setOutgoingByteCapacity(1800)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let pending = Task {
                await transport.handleRequest(
                    HTTPRequest(
                        method: "POST",
                        headers: [
                            "Content-Type": "application/json",
                            "Accept": "\(ContentType.json), \(ContentType.sse)",
                            "Authorization": "Bearer test-token",
                        ],
                        body: Data(#"{"jsonrpc":"2.0","id":"exit-\#(mode)","method":"tools/call","params":{"name":"flood"}}"#.utf8)
                    )
                )
            }
            let internalID = try await nextServerRequestID(transport)

            try await transport.send(
                makeLargeNotification(seq: 0, payloadSize: 900),
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            let response = await pending.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream for \(mode)")
                return
            }
            // Send 4 more 900-byte notifications so droppedCount == 4 (> 1).
            for seq in 1...4 {
                try await transport.send(
                    makeLargeNotification(seq: seq, payloadSize: 900),
                    options: TransportSendOptions(relatedRequestID: .string(internalID))
                )
            }

            switch mode {
            case .abandon:
                // Drain the buffered event so the consumer suspends on the next SSE chunk,
                // then cancel the consumer task to trigger channel.cancel() -> abandon().
                let consumer = Task {
                    for try await _ in stream {}
                }
                #expect(await eventually { await transport.hasSuspendedSSEWaiter })
                consumer.cancel()
                _ = try? await consumer.value
            case .cancellation:
                let cancelReq = HTTPRequest(
                    method: "POST",
                    headers: [
                        "Content-Type": "application/json",
                        "Accept": ContentType.json,
                        "Authorization": "Bearer test-token",
                    ],
                    body: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"exit-cancellation"}}"#.utf8)
                )
                _ = await transport.handleRequest(cancelReq)
            case .terminate:
                await transport.disconnect()
            }

            #expect(
                await eventually {
                    logHandler.entries.contains {
                        $0.message.contains("Dropped buffered SSE notifications")
                    }
                }
            )
            let summaryWarnings = logHandler.entries.filter {
                $0.message.contains("Dropped buffered SSE notifications")
            }
            #expect(summaryWarnings.count == 1)
            #expect(summaryWarnings.first?.metadata["droppedCount"]?.description == "4")
        }
    }

    @Test("SSEByteRingBuffer and KeepAliveWaiterState primitives preserve invariants")
    func testSSEByteRingBufferAndKeepAliveWaiterStatePrimitives() async {
        // 1. SSEByteRingBuffer: FIFO, exact byte accounting, popFirst(where:) head/interior/none,
        //    compaction past head >= 64, and clear().
        struct Item: SSEBufferedEntry, Equatable {
            let id: Int
            let byteCount: Int
            let droppable: Bool
        }

        var ring = SSEByteRingBuffer<Item>()
        #expect(ring.isEmpty && ring.count == 0 && ring.bufferedBytes == 0)
        #expect(ring.popFirst() == nil)
        #expect(ring.popFirst(where: \.droppable) == nil)

        ring.append(Item(id: 1, byteCount: 10, droppable: false))
        ring.append(Item(id: 2, byteCount: 20, droppable: true))
        ring.append(Item(id: 3, byteCount: 30, droppable: false))
        ring.append(Item(id: 4, byteCount: 40, droppable: true))
        #expect(ring.count == 4 && ring.bufferedBytes == 100)

        // Interior match skips non-droppable head and preserves FIFO of remaining items.
        #expect(ring.popFirst(where: \.droppable) == Item(id: 2, byteCount: 20, droppable: true))
        #expect(ring.count == 3 && ring.bufferedBytes == 80)
        #expect(ring.popFirst(where: \.droppable) == Item(id: 4, byteCount: 40, droppable: true))
        #expect(ring.count == 2 && ring.bufferedBytes == 40)
        // No droppable items left -> returns nil without mutating remaining non-droppable items.
        #expect(ring.popFirst(where: \.droppable) == nil)
        #expect(ring.popFirst() == Item(id: 1, byteCount: 10, droppable: false))
        #expect(ring.popFirst() == Item(id: 3, byteCount: 30, droppable: false))
        #expect(ring.isEmpty && ring.bufferedBytes == 0)

        // Compaction across >64 pops preserves exact order and byte count.
        for i in 0..<150 {
            ring.append(Item(id: i, byteCount: i + 1, droppable: true))
        }
        for i in 0..<100 {
            #expect(ring.popFirst(where: \.droppable) == Item(id: i, byteCount: i + 1, droppable: true))
        }
        #expect(ring.count == 50)
        let expectedRemaining = (100..<150).reduce(0) { $0 + ($1 + 1) }
        #expect(ring.bufferedBytes == expectedRemaining)
        let cleared = ring.clear()
        #expect(ring.isEmpty && ring.count == 0 && ring.bufferedBytes == 0)
        #expect(!cleared.isEmpty)

        // 2. KeepAliveWaiterState: generation counting, timer-before-install race, stale
        //    generation rejection, cancelPendingWait, and takeWaiter.
        enum Outcome: Equatable, Sendable { case data(Int), keepAlive, finished }
        final class TestChannel: CancellableSSEChannel {
            let state = Mutex(KeepAliveWaiterState<Outcome>())
            let cancelled = Mutex(false)
            func cancel() {
                cancelled.withLock { $0 = true }
                let waiter = state.withLock { $0.takeWaiter() }
                waiter?.resume(returning: .finished)
            }
        }

        // Case 2a: fireKeepAlive fires BEFORE installWaiter -> installWaiter returns false;
        // afterward, installing a newer waiter rejects stale genA without disturbing genNext.
        let chA = TestChannel()
        let genA = chA.state.withLock { $0.beginWait() }
        let earlyWaiter = chA.state.withLock { $0.fireKeepAlive(generation: genA) }
        #expect(earlyWaiter == nil)
        let outcomeA: Outcome = await withCheckedContinuation { cont in
            let installed = chA.state.withLock { $0.installWaiter(cont, for: genA) }
            #expect(!installed)
            cont.resume(returning: .keepAlive)
        }
        #expect(outcomeA == .keepAlive)
        #expect(chA.state.withLock { !$0.hasWaiter })
        let genNext = chA.state.withLock { $0.beginWait() }
        let nextWaitTask = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
                let installed = chA.state.withLock { $0.installWaiter(cont, for: genNext) }
                if !installed {
                    cont.resume(returning: .keepAlive)
                }
            }
        }
        #expect(await eventually { chA.state.withLock { $0.hasWaiter } })
        // Stale genA must be ignored and must not consume or disturb genNext's waiter.
        #expect(chA.state.withLock { $0.fireKeepAlive(generation: genA) } == nil)
        #expect(chA.state.withLock { $0.hasWaiter })
        let liveWaiter = chA.state.withLock { $0.fireKeepAlive(generation: genNext) }
        #expect(liveWaiter != nil)
        liveWaiter?.resume(returning: .keepAlive)
        #expect(await nextWaitTask.value == .keepAlive)

        // Case 2b: cancelPendingWait invalidates generation so a racing fireKeepAlive is ignored.
        let genB = chA.state.withLock { $0.beginWait() }
        chA.state.withLock { $0.cancelPendingWait() }
        #expect(chA.state.withLock { $0.fireKeepAlive(generation: genB) } == nil)

        // Case 2c: awaitOutcome suspends, installs waiter, and resumes on takeWaiter().
        let chC = TestChannel()
        let genC = chC.state.withLock { $0.beginWait() }
        let waitTask = Task {
            await KeepAliveWaiterState<Outcome>.awaitOutcome(
                channel: chC,
                interval: nil,
                generation: genC,
                onFire: { _, _ in },
                installOrImmediate: { cont in
                    let installed = chC.state.withLock { $0.installWaiter(cont, for: genC) }
                    return installed ? nil : .keepAlive
                }
            )
        }
        #expect(await eventually { chC.state.withLock { $0.hasWaiter } })
        let taken = chC.state.withLock { $0.takeWaiter() }
        #expect(taken != nil)
        taken?.resume(returning: .data(42))
        #expect(await waitTask.value == .data(42))

        // Case 2d: cancelling awaitOutcome task invokes channel.cancel() and finishes cleanly.
        let chD = TestChannel()
        let genD = chD.state.withLock { $0.beginWait() }
        let cancelTask = Task {
            await KeepAliveWaiterState<Outcome>.awaitOutcome(
                channel: chD,
                interval: .seconds(60),
                generation: genD,
                onFire: { ch, gen in
                    let w = ch.state.withLock { $0.fireKeepAlive(generation: gen) }
                    w?.resume(returning: .keepAlive)
                },
                installOrImmediate: { cont in
                    let installed = chD.state.withLock { $0.installWaiter(cont, for: genD) }
                    return installed ? nil : .keepAlive
                }
            )
        }
        #expect(await eventually { chD.state.withLock { $0.hasWaiter } })
        cancelTask.cancel()
        #expect(await cancelTask.value == .finished)
        #expect(chD.cancelled.withLock { $0 })
    }

    @Test("StatelessHTTPServerTransport preserves notifications before oversized response and never evicts server-to-client requests")
    func testStatelessOversizedResponsePreservesNotificationsAndEvictionPreservesServerRequests() async throws {
        // 1. Oversized terminal response (>= byteCapacity) must NOT evict buffered notifications.
        do {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.stateless.bigresp") { _ in logHandler }
            let byteCap = 2048
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil, logger: logger)
            await transport.setOutgoingByteCapacity(byteCap)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let pending = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":"bigresp-1","method":"tools/call","params":{"name":"work"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let internalID = try await nextServerRequestID(transport)

            // Buffer 3 small notifications well under byteCap.
            for seq in 0..<3 {
                try await transport.send(
                    makeLargeNotification(seq: seq, payloadSize: 100),
                    options: TransportSendOptions(relatedRequestID: .string(internalID))
                )
            }
            let response = await pending.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream")
                return
            }

            // Send a terminal response larger than byteCap; all 3 notifications must survive.
            let bigPayload = String(repeating: "R", count: byteCap * 2)
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"\#(bigPayload)"}]}}"#.utf8)
            )

            var chunks: [String] = []
            for try await chunk in stream {
                chunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(chunks.count == 4)
            #expect(chunks[0].contains("large-0-"))
            #expect(chunks[1].contains("large-1-"))
            #expect(chunks[2].contains("large-2-"))
            #expect(chunks[3].contains(bigPayload))
            #expect(logHandler.entries.isEmpty)
        }

        // 2. Notification flood eviction must NEVER drop a buffered server-to-client request.
        do {
            let byteCap = 2400
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
            await transport.setOutgoingByteCapacity(byteCap)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let pending = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":"srvreq-1","method":"tools/call","params":{"name":"work"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let internalID = try await nextServerRequestID(transport)

            // Buffer a server-to-client request first, then flood notifications past byteCap.
            let serverReq = Data(
                #"{"jsonrpc":"2.0","id":"srv-elicit-1","method":"elicitation/create","params":{"message":"confirm?"}}"#.utf8
            )
            try await transport.send(
                serverReq,
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            let response = await pending.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream")
                return
            }

            for seq in 0..<12 {
                try await transport.send(
                    makeLargeNotification(seq: seq, payloadSize: 900),
                    options: TransportSendOptions(relatedRequestID: .string(internalID))
                )
            }
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"done"}]}}"#.utf8)
            )

            var chunks: [String] = []
            for try await chunk in stream {
                chunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(chunks.first?.contains(#""id":"srv-elicit-1""#) == true)
            #expect(chunks.last?.contains(#""text":"done""#) == true)
            // Older notifications were evicted while the server-to-client request survived intact.
            #expect(chunks.count < 14)
        }

        // 3. When buffered server-to-client requests leave no room for an incoming message:
        //    (a) a droppable notification is dropped without evicting existing smaller buffered
        //        notifications, and
        //    (b) a second non-droppable server-to-client request throws instead of bypassing
        //        the byte cap.
        do {
            let req1 = Data(
                #"{"jsonrpc":"2.0","id":"srv-req-1","method":"elicitation/create","params":{"message":"\#(String(repeating: "q", count: 400))"}}"#
                    .utf8
            )
            let smallNotif = makeLargeNotification(seq: 10, payloadSize: 50)
            let bigNotif = makeLargeNotification(seq: 11, payloadSize: 300)
            let req2 = Data(
                #"{"jsonrpc":"2.0","id":"srv-req-2","method":"elicitation/create","params":{"message":"\#(String(repeating: "r", count: 300))"}}"#
                    .utf8
            )
            let req1Bytes = SSEEvent.message(data: req1).formatted().count
            let smallBytes = SSEEvent.message(data: smallNotif).formatted().count
            let byteCap = req1Bytes + smallBytes
            #expect(req1Bytes + SSEEvent.message(data: bigNotif).formatted().count > byteCap)
            #expect(req1Bytes + SSEEvent.message(data: req2).formatted().count > byteCap)

            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
            await transport.setOutgoingByteCapacity(byteCap)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let pending = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":"req-cap-1","method":"tools/call","params":{"name":"elicit"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let internalID = try await nextServerRequestID(transport)

            try await transport.send(req1, options: TransportSendOptions(relatedRequestID: .string(internalID)))
            let response = await pending.value
            guard case .stream(let stream) = response.body else {
                Issue.record("Expected SSE stream")
                return
            }

            // Fill remaining capacity with `smallNotif`.
            try await transport.send(smallNotif, options: TransportSendOptions(relatedRequestID: .string(internalID)))

            // `bigNotif` cannot fit even if `smallNotif` were evicted -> drop `bigNotif` and KEEP `smallNotif`.
            try await transport.send(bigNotif, options: TransportSendOptions(relatedRequestID: .string(internalID)))

            // `req2` cannot fit behind `req1` -> reject with MCPError.internalError rather than bypassing byteCap.
            do {
                try await transport.send(req2, options: TransportSendOptions(relatedRequestID: .string(internalID)))
                Issue.record("Expected second server-to-client request exceeding byteCap to throw")
            } catch let error as MCPError {
                guard case .internalError = error else {
                    Issue.record("Expected MCPError.internalError, got \(error)")
                    return
                }
            }

            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"ok"}]}}"#.utf8)
            )

            var chunks: [String] = []
            for try await chunk in stream {
                chunks.append(String(decoding: chunk, as: UTF8.self))
            }
            #expect(chunks.count == 3)
            #expect(chunks[0].contains(#""id":"srv-req-1""#))
            #expect(chunks[1].contains("large-10-"))
            #expect(!chunks.contains { $0.contains("large-11-") })
            #expect(!chunks.contains { $0.contains(#""id":"srv-req-2""#) })
            #expect(chunks[2].contains(#""text":"ok""#))
        }
    }

    @Test("StatelessHTTPServerTransport rejects server-to-client request when client does not accept SSE")
    func testStatelessRejectsServerRequestWithoutSSEAccept() async throws {
        let logHandler = CapturingLogHandler()
        let logger = Logger(label: "mcp.test.stateless.nosse") { _ in logHandler }
        let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil, logger: logger)
        try await transport.connect()
        defer { Task { await transport.disconnect() } }

        let pending = Task {
            await transport.handleRequest(
                makeStatelessPOSTRequest(
                    body: Data(#"{"jsonrpc":"2.0","id":"no-sse\r\n1","method":"tools/call","params":{"name":"elicit"}}"#.utf8),
                    accept: ContentType.json
                )
            )
        }
        let internalID = try await nextServerRequestID(transport)

        // Notifications are still dropped silently when the client does not accept SSE.
        try await transport.send(
            makeLargeNotification(seq: 1, payloadSize: 32),
            options: TransportSendOptions(relatedRequestID: .string(internalID))
        )

        // Server-to-client requests fail explicitly instead of silently stranding the server handler.
        let serverRequest = Data(
            #"{"jsonrpc":"2.0","id":"srv-nosse-1","method":"elicitation/create","params":{"message":"confirm"}}"#.utf8
        )
        do {
            try await transport.send(
                serverRequest,
                options: TransportSendOptions(relatedRequestID: .string(internalID))
            )
            Issue.record("Expected server-to-client request to throw when client does not accept SSE")
        } catch let error as MCPError {
            guard case .internalError(let message) = error else {
                Issue.record("Expected MCPError.internalError, got \(error)")
                return
            }
            #expect(message?.contains("text/event-stream") == true)
        }

        let warnings = logHandler.entries.filter {
            $0.message.contains("Rejected outgoing server-to-client request: client does not accept SSE")
        }
        #expect(warnings.count == 1)
        let loggedID = warnings.first?.metadata["requestID"]?.description ?? ""
        #expect(!loggedID.isEmpty)
        #expect(!loggedID.contains("\r") && !loggedID.contains("\n"))

        // The exchange still finishes cleanly with its single JSON response.
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[{"type":"text","text":"done"}]}}"#.utf8)
        )
        let response = await pending.value
        #expect(response.statusCode == 200)
        guard case .data(let body) = response.body else {
            Issue.record("Expected single JSON response body")
            return
        }
        let bodyText = String(decoding: body, as: UTF8.self)
        #expect(bodyText.contains(#""text":"done""#))
    }

    @Test("Stateful and Stateless HTTP server transports honor exact-fill SSE byte boundaries")
    func testHTTPServerSSEExactFillByteBoundaries() async throws {
        // 1. Stateless exact-fill: 2 SSE-formatted notifications summing to exact byteCap -> 0 drops;
        //    a 3rd notification evicts the oldest.
        do {
            let n0 = makeLargeNotification(seq: 0, payloadSize: 200)
            let n1 = makeLargeNotification(seq: 1, payloadSize: 200)
            let n2 = makeLargeNotification(seq: 2, payloadSize: 200)
            let exactCap = SSEEvent.message(data: n0).formatted().count + SSEEvent.message(data: n1).formatted().count

            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.stateless.exact") { _ in logHandler }
            let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil, logger: logger)
            await transport.setOutgoingByteCapacity(exactCap)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            // Subcase A: exact fill (n0 + n1 == exactCap) -> 0 drops.
            let pendingA = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":"ex-a","method":"tools/call","params":{"name":"w"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let idA = try await nextServerRequestID(transport)
            try await transport.send(n0, options: TransportSendOptions(relatedRequestID: .string(idA)))
            let respA = await pendingA.value
            guard case .stream(let streamA) = respA.body else {
                Issue.record("Expected SSE stream A")
                return
            }
            try await transport.send(n1, options: TransportSendOptions(relatedRequestID: .string(idA)))
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(idA)","result":{"content":[]}}"#.utf8)
            )
            var chunksA: [String] = []
            for try await chunk in streamA { chunksA.append(String(decoding: chunk, as: UTF8.self)) }
            #expect(chunksA.count == 3)
            #expect(chunksA[0].contains("large-0-") && chunksA[1].contains("large-1-"))
            #expect(logHandler.entries.isEmpty)

            // Subcase B: exact fill + 1 extra event -> evicts n0, keeps n1 and n2.
            let pendingB = Task {
                await transport.handleRequest(
                    makeStatelessPOSTRequest(
                        body: Data(#"{"jsonrpc":"2.0","id":"ex-b","method":"tools/call","params":{"name":"w"}}"#.utf8),
                        accept: "\(ContentType.json), \(ContentType.sse)"
                    )
                )
            }
            let idB = try await nextServerRequestID(transport)
            try await transport.send(n0, options: TransportSendOptions(relatedRequestID: .string(idB)))
            let respB = await pendingB.value
            guard case .stream(let streamB) = respB.body else {
                Issue.record("Expected SSE stream B")
                return
            }
            try await transport.send(n1, options: TransportSendOptions(relatedRequestID: .string(idB)))
            try await transport.send(n2, options: TransportSendOptions(relatedRequestID: .string(idB)))
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":"\#(idB)","result":{"content":[]}}"#.utf8)
            )
            var chunksB: [String] = []
            for try await chunk in streamB { chunksB.append(String(decoding: chunk, as: UTF8.self)) }
            #expect(chunksB.count == 3)
            #expect(chunksB[0].contains("large-1-") && chunksB[1].contains("large-2-"))
        }

        // 2. Stateful exact-fill: priming + 2 data events summing to exact byteCap stay attached;
        //    1 additional byte detaches the live stream.
        do {
            let transport = StatefulHTTPServerTransport(
                sessionIDGenerator: UUIDSessionIDGenerator(),
                validators: [],
                keepAliveInterval: nil
            )
            defer { Task { await transport.disconnect() } }
            let sessionID = try await initializeSession(transport: transport)

            let ev1 = makeLargeNotification(seq: 1, payloadSize: 200)
            let ev2 = makeLargeNotification(seq: 2, payloadSize: 200)
            // After initializeSession (counters 1–2) and standalone GET priming (g_3),
            // ev1 and ev2 carry exact event IDs g_4 and g_5.
            let formatted1 = SSEEvent.message(data: ev1, id: "g_4").formatted()
            let formatted2 = SSEEvent.message(data: ev2, id: "g_5").formatted()
            let exactCap = formatted1.count + formatted2.count
            await transport.setMaximumBufferedSSEBytes(exactCap)

            // Open standalone GET stream and consume its priming event (g_3) so buffer starts empty.
            let getResp = await transport.handleRequest(
                makeGETRequest(sessionID: sessionID)
            )
            guard case .stream(let stream) = getResp.body else {
                Issue.record("Expected standalone GET SSE stream")
                return
            }
            var iter = stream.makeAsyncIterator()
            let priming = try #require(try await iter.next())
            #expect(String(decoding: priming, as: UTF8.self).contains("id: g_3\n"))

            // Consumer is not calling next() yet, so send ev1 + ev2 -> exact fill (== exactCap)!
            try await transport.send(ev1)
            try await transport.send(ev2)

            // Drain ev1 and ev2; verify exact wire byte sum and that stream stays attached.
            let got1 = try #require(try await iter.next())
            let got2 = try #require(try await iter.next())
            #expect(got1.count + got2.count == exactCap)
            #expect(String(decoding: got1, as: UTF8.self).contains("id: g_4\n"))
            #expect(String(decoding: got2, as: UTF8.self).contains("id: g_5\n"))

            // Now send ev3 (g_6, 200-byte payload) + ev4 (g_7, 201-byte payload) -> exactCap + 1 byte!
            // Stream must detach on ev4 after delivering ev3.
            let ev3 = makeLargeNotification(seq: 3, payloadSize: 200)
            let ev4 = makeLargeNotification(seq: 4, payloadSize: 201)
            #expect(
                SSEEvent.message(data: ev3, id: "g_6").formatted().count
                    + SSEEvent.message(data: ev4, id: "g_7").formatted().count == exactCap + 1
            )
            try await transport.send(ev3)
            try await transport.send(ev4)

            let got3 = try #require(try await iter.next())
            #expect(String(decoding: got3, as: UTF8.self).contains("large-3-"))
            let end = try await iter.next()
            #expect(end == nil)
        }
    }
}
