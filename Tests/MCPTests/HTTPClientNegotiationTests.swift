import Foundation
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if swift(>=6.1)
@Suite("HTTP client initialization and negotiation", .timeLimit(.minutes(2)))
struct HTTPClientNegotiationTests {
    private let endpoint = URL(string: "http://127.0.0.1:9/mcp")!

    private struct RequestRecord: Sendable {
        let method: String?
        let version: String?
        let rpcMethod: String?
    }

    private func configuration(key: String) -> URLSessionConfiguration {
        let configuration = HTTPClientTransport.defaultConfiguration
        configuration.protocolClasses = [IsolatedMockURLProtocol.self]
        configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
        return configuration
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            result.append(contentsOf: buffer[..<count])
        }
        return result
    }

    private static func reply(
        _ request: URLRequest, status: Int = 200, data: Data = Data(), headers: [String: String] = [:]
    ) -> (HTTPURLResponse, Data) {
        var headers = headers
        if !data.isEmpty && !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
            headers["Content-Type"] = "application/json"
        }
        return (HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: headers)!, data)
    }

    private static func response(_ id: Value, result: Value) throws -> Data {
        try JSONEncoder().encode(Value.object(["jsonrpc": "2.0", "id": id, "result": result]))
    }

    private static let initializeResult: Value = [
        "protocolVersion": .string(Version.v2025_11_25), "capabilities": [:],
        "serverInfo": ["name": "legacy", "version": "1"],
    ]

    @Test("Unknown initial revision and negative session wait are explicit values")
    func initialValues() async {
        let transport = HTTPClientTransport(endpoint: endpoint, sessionIDWaitTimeout: .seconds(-1))
        #expect(await transport.protocolVersion == nil)
        #expect(await transport.sessionIDWaitTimeout == .zero)
        await transport.disconnect()
        let trailing = HTTPClientTransport(endpoint: endpoint) { request in
            request.setValue("example", forHTTPHeaderField: "X-Client")
        }
        #expect(await trailing.protocolVersion == nil)
        #expect(await trailing.maximumMessageLength == 16 << 20)
        await trailing.disconnect()
    }

    /// Runs `body`, then `cleanup`, awaited on both the success and the error path, so no
    /// transport, URL session or gate outlives the test.
    private func withCleanup(
        _ body: () async throws -> Void, cleanup: () async -> Void
    ) async throws {
        do {
            try await body()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("The trailing request modifier runs with the single initializer")
    func trailingModifier() async throws {
        let key = UUID().uuidString
        let headers = Mutex<[String?]>([])
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            headers.withLock { $0.append(request.value(forHTTPHeaderField: "X-Modifier")) }
            return Self.reply(request, status: 202)
        }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key)) { request in
            request.setValue("trailing", forHTTPHeaderField: "X-Modifier")
        }
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/test"}"#.utf8))
        } cleanup: {
            await transport.disconnect()
        }
        #expect(headers.withLock { $0 } == ["trailing"])
    }

    @Test("An optional request modifier variable forwards unchanged", arguments: [true, false])
    func optionalModifier(enabled: Bool) async throws {
        let key = UUID().uuidString
        let headers = Mutex<[String?]>([])
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            headers.withLock { $0.append(request.value(forHTTPHeaderField: "X-Modifier")) }
            return Self.reply(request, status: 202)
        }
        let modifier: (@Sendable (inout URLRequest) async throws -> Void)?
        if enabled {
            modifier = { request in request.setValue("optional", forHTTPHeaderField: "X-Modifier") }
        } else {
            modifier = nil
        }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            maximumMessageLength: 512, opensStandaloneStream: false, requestModifier: modifier)
        #expect(await transport.maximumMessageLength == 512)
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/test"}"#.utf8))
        } cleanup: {
            await transport.disconnect()
        }
        #expect(headers.withLock { $0 } == [enabled ? "optional" : nil])
    }

    @Test("Unnegotiated initialize and stateless POSTs retain their protocol headers")
    func preNegotiationHeaders() async throws {
        let key = UUID().uuidString
        let records = Mutex<[RequestRecord]>([])
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            // Record before decoding: a spurious GET has no body and must still be recorded.
            let body = Self.body(of: request)
            let object = body.isEmpty ? [:] : try JSONDecoder().decode(Value.self, from: body).objectValue ?? [:]
            records.withLock { $0.append(.init(method: request.httpMethod,
                version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion),
                rpcMethod: object["method"]?.stringValue)) }
            guard request.httpMethod == "POST" else { return Self.reply(request, status: 405) }
            return Self.reply(request, data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                headers: [HTTPHeaderName.sessionID: "raw-session"])
        }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            sessionIDWaitTimeout: .zero)
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            // Reading raw initialize does not invoke Client's negotiation callback.
            #expect(await transport.protocolVersion == nil)
            #expect(await transport.sessionID == "raw-session")
            try await transport.send(Data(
                #"{"jsonrpc":"2.0","id":2,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#.utf8))
            // Give a regression time to open a GET before reading the records.
            try await Task.sleep(for: .milliseconds(200))
        } cleanup: {
            await transport.disconnect()
        }
        let sent = records.withLock { $0 }
        #expect(sent.map(\.method) == ["POST", "POST"])
        #expect(sent.map(\.version) == [Version.latestHandshake, Version.v2026_07_28])
        #expect(await transport.protocolVersion == nil)
    }

    @Test("Direct callers configure a handshake revision or report negotiation", arguments: [true, false])
    func directUsage(explicitVersion: Bool) async throws {
        let key = UUID().uuidString
        let gets = Mutex<[String?]>([])
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                gets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion)) }
                return Self.reply(request, status: 405)
            }
            return Self.reply(request, data: try Self.response(1, result: Self.initializeResult),
                headers: [HTTPHeaderName.sessionID: "raw-session"])
        }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            sessionIDWaitTimeout: .zero, protocolVersion: explicitVersion ? Version.v2025_11_25 : nil)
        try await withCleanup {
            try await transport.connect()
            if explicitVersion {
                // An explicit revision permits GET immediately, without Client or initialize.
                #expect(await eventually { gets.withLock { !$0.isEmpty } })
            }
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            if !explicitVersion {
                #expect(await transport.protocolVersion == nil)
                #expect(gets.withLock { $0.isEmpty })
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            }
            #expect(await eventually { gets.withLock { $0.count == 1 } })
        } cleanup: {
            await transport.disconnect()
        }
        #expect(gets.withLock { $0 } == [Version.v2025_11_25])
    }

    @Test("didNegotiate before connect() takes effect at connect()", arguments: [true, false])
    func negotiateBeforeConnect(handshake: Bool) async throws {
        let key = UUID().uuidString
        let gets = Mutex(0)
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" { gets.withLock { $0 += 1 } }
            return Self.reply(request, status: 405)
        }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            sessionIDWaitTimeout: .zero)
        let version = handshake ? Version.v2025_11_25 : Version.v2026_07_28
        try await withCleanup {
            await transport.didNegotiate(protocolVersion: version)
            // Not connected yet: nothing may start.
            try await Task.sleep(for: .milliseconds(100))
            #expect(gets.withLock { $0 } == 0)
            try await transport.connect()
            if handshake {
                #expect(await eventually { gets.withLock { $0 } == 1 })
            } else {
                try await Task.sleep(for: .milliseconds(200))
                #expect(gets.withLock { $0 } == 0)
            }
        } cleanup: {
            await transport.disconnect()
        }
        #expect(await transport.protocolVersion == version)
    }

    @Test("Back to a handshake revision after a stateless one, GET waits for the session ID again")
    func statelessThenHandshakeWaitsForSession() async throws {
        let key = UUID().uuidString
        let getSessions = Mutex<[String?]>([])
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getSessions.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            return Self.reply(request, data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                headers: [HTTPHeaderName.sessionID: "after-switch"])
        }
        // A long wait: a regression that reuses the ended signal opens GET at once, without
        // a session ID.
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60))
        try await withCleanup {
            try await transport.connect()
            await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            try await Task.sleep(for: .milliseconds(200))
            #expect(getSessions.withLock { $0 }.isEmpty, "GET opened without waiting for a session ID")
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            #expect(await eventually { getSessions.withLock { $0.count == 1 } })
        } cleanup: {
            await transport.disconnect()
        }
        #expect(getSessions.withLock { $0 } == ["after-switch"])
    }

    @Test("A huge sessionIDWaitTimeout does not overflow the clock")
    func hugeSessionWait() async throws {
        let key = UUID().uuidString
        await IsolatedMockURLProtocol.setHandler(key: key) { request in Self.reply(request, status: 405) }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(Int64.max), protocolVersion: Version.v2025_11_25)
        #expect(await transport.sessionIDWaitTimeout == .seconds(Int64.max))
        try await withCleanup {
            // connect() starts the GET task, which waits for a session ID with this timeout.
            try await transport.connect()
            try await Task.sleep(for: .milliseconds(100))
        } cleanup: {
            await transport.disconnect()
        }
    }

    @Test("Default automatic clients never open GET against stateless servers", arguments: [false, true])
    func automaticStatelessHasNoGET(delayedDiscovery: Bool) async throws {
        let key = UUID().uuidString
        let records = Mutex<[RequestRecord]>([])
        let entered = Mutex<ContinuousClock.Instant?>(nil)
        let gate = AuthorizerGate()
        let serverTransport = StatelessHTTPServerTransport()
        let server = Server(info: .init(name: "stateless", version: "1"),
            configuration: .init(protocolVersions: Version.stateless))
        try await server.start(transport: serverTransport)
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            let body = Self.body(of: request)
            let object = body.isEmpty ? nil : try JSONDecoder().decode(Value.self, from: body).objectValue
            let method = object?["method"]?.stringValue
            records.withLock { $0.append(.init(method: request.httpMethod,
                version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion), rpcMethod: method)) }
            if method == DiscoverServer.name && delayedDiscovery {
                entered.withLock { $0 = .now }
                await gate.wait()
            }
            let response = await serverTransport.handleRequest(HTTPRequest(method: request.httpMethod ?? "POST",
                headers: request.allHTTPHeaderFields ?? [:], body: body, path: "/mcp"))
            var data = Data()
            switch response.body {
            case .empty: break
            case .data(let bytes): data = bytes
            case .stream(let stream): for try await chunk in stream { data.append(chunk) }
            }
            return Self.reply(request, status: response.statusCode, data: data, headers: response.headers)
        }
        let configuration = configuration(key: key)
        // The first case uses every transport and client default except its test URL session.
        // The second shortens the session wait and lifts the discovery deadline, so a stalled
        // runner can't fall back to initialize while discovery is held.
        let transport = delayedDiscovery
            ? HTTPClientTransport(endpoint: endpoint, configuration: configuration, sessionIDWaitTimeout: .milliseconds(5))
            : HTTPClientTransport(endpoint: endpoint, configuration: configuration)
        let client = Client(
            info: .init(name: "automatic", version: "1"),
            configuration: delayedDiscovery ? .init(discoveryTimeout: nil) : .init())
        let connecting = Task { try await client.connect(transport: transport) }
        try await withCleanup {
            if delayedDiscovery {
                #expect(await eventually {
                    guard let began = entered.withLock({ $0 }) else { return false }
                    return ContinuousClock.now - began > .milliseconds(100)
                })
                #expect(await transport.protocolVersion == nil)
                #expect(records.withLock { $0.allSatisfy { $0.method == "POST" } })
                await gate.open()
            }
            let connected = try await connecting.value
            #expect(connected.isStateless)
            #expect(await transport.protocolVersion == Version.v2026_07_28)
            try await client.ping()
        } cleanup: {
            await gate.open()
            connecting.cancel()
            _ = await connecting.result
            await client.disconnect()
            await server.stop()
        }
        let sent = records.withLock { $0 }
        #expect(sent.allSatisfy { $0.method == "POST" })
        #expect(sent.first?.rpcMethod == DiscoverServer.name)
        #expect(sent.allSatisfy { $0.version == Version.v2026_07_28 })
    }

    @Test("Automatic fallback opens GET only after handshake negotiation")
    func automaticHandshakeStartsGETAfterNegotiation() async throws {
        struct GetRecord: Sendable {
            let afterInitialize: Bool
            let version: String?
            let sessionID: String?
        }
        let key = UUID().uuidString
        let gate = AuthorizerGate()
        let entered = Mutex<ContinuousClock.Instant?>(nil)
        let replied = Mutex(false)
        let gets = Mutex<[GetRecord]>([])
        let initializeVersions = Mutex<[String?]>([])
        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                gets.withLock { $0.append(.init(
                    afterInitialize: replied.withLock { $0 },
                    version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion),
                    sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))) }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(DiscoverServer.name) {
                return Self.reply(request, data: try JSONEncoder().encode(Value.object([
                    "jsonrpc": "2.0", "id": object["id"] ?? .null,
                    "error": ["code": -32601, "message": "Method not found"],
                ])))
            }
            if object["method"] == .string(Initialize.name) {
                initializeVersions.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion))
                }
                entered.withLock { $0 = .now }
                await gate.wait()
                replied.withLock { $0 = true }
                return Self.reply(request, data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "negotiated"])
            }
            return Self.reply(request, status: 202)
        }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(5))
        let client = Client(info: .init(name: "automatic", version: "1"))
        let connecting = Task { try await client.connect(transport: transport) }
        try await withCleanup {
            #expect(await eventually {
                guard let began = entered.withLock({ $0 }) else { return false }
                return ContinuousClock.now - began > .milliseconds(100)
            })
            #expect(await transport.protocolVersion == nil)
            #expect(gets.withLock { $0 }.isEmpty)
            await gate.open()
            let connected = try await connecting.value
            #expect(!connected.isStateless)
            #expect(await transport.protocolVersion == Version.v2025_11_25)
            #expect(await eventually { gets.withLock { $0.count == 1 } })
        } cleanup: {
            await gate.open()
            connecting.cancel()
            _ = await connecting.result
            await client.disconnect()
        }
        #expect(initializeVersions.withLock { $0 } == [Version.latestHandshake])
        let get = try #require(gets.withLock { $0 }.first)
        #expect(get.afterInitialize)
        #expect(get.version == Version.v2025_11_25)
        #expect(get.sessionID == "negotiated")
    }

    @Test("URLSession network failures remain unwrapped URLError values")
    func urlErrorPassesThrough() async throws {
        let key = UUID().uuidString
        await IsolatedMockURLProtocol.setHandler(key: key) { _ in throw URLError(.timedOut) }
        let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration(key: key),
            opensStandaloneStream: false)
        try await withCleanup {
            try await transport.connect()
            await #expect {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
            } throws: { error in
                (error as? URLError)?.code == .timedOut && !(error is MCPError)
            }
        } cleanup: {
            await transport.disconnect()
        }
    }
}
#endif
