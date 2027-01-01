import Foundation
import Logging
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

    /// Keyed `URLProtocol` that can deliver response headers immediately and keep
    /// a response body open until cancelled by the client (`stopLoading()`).
    private final class KeyedStreamingURLProtocol: URLProtocol {
        enum Action: Sendable {
            case complete(HTTPURLResponse, Data)
            /// Sends headers and optional initial bytes, then holds the response open
            /// until `stopLoading()` invokes `onStop`.
            case holdOpen(HTTPURLResponse, Data, onStop: @Sendable () -> Void)
            /// Sends headers, then runs `drive` asynchronously to emit chunks and finish
            /// (each callback isolated in its own `stop.ifLoading` block).
            case stream(
                HTTPURLResponse,
                drive: @Sendable (
                    _ emit: @escaping @Sendable (Data) -> Void,
                    _ finish: @escaping @Sendable () -> Void
                ) async -> Void)
        }

        static let sessionKeyHeader = "X-MCP-Streaming-Test-Key"
        private static let handlers = Mutex<[String: @Sendable (URLRequest) -> Action]>([:])

        static func setHandler(key: String, handler: @escaping @Sendable (URLRequest) -> Action) {
            handlers.withLock { $0[key] = handler }
        }

        static func clearHandler(key: String) {
            _ = handlers.withLock { $0.removeValue(forKey: key) }
        }

        private let stop = URLProtocolStop()
        private let onStop = Mutex<(@Sendable () -> Void)?>(nil)
        private let streamTask = Mutex<Task<Void, Never>?>(nil)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = request.value(forHTTPHeaderField: Self.sessionKeyHeader)
            let handler = key.flatMap { k in Self.handlers.withLock { $0[k] } }
            guard let handler else {
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                }
                return
            }
            switch handler(request) {
            case .complete(let response, let data):
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                if !data.isEmpty {
                    stop.ifLoading(self) { [self] in
                        client?.urlProtocol(self, didLoad: data)
                    }
                }
                stop.ifLoading(self) { [self] in
                    client?.urlProtocolDidFinishLoading(self)
                }
            case .holdOpen(let response, let data, let stopCallback):
                onStop.withLock { $0 = stopCallback }
                if stop.isStopped {
                    onStop.withLock { cb -> (@Sendable () -> Void)? in defer { cb = nil }; return cb }?()
                    return
                }
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                if !data.isEmpty {
                    stop.ifLoading(self) { [self] in
                        client?.urlProtocol(self, didLoad: data)
                    }
                }
            case .stream(let response, let drive):
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                let loader = SendableURLProtocol(self)
                let task = Task.detached { [stop = self.stop] in
                    await drive(
                        { chunk in
                            guard !chunk.isEmpty else { return }
                            stop.ifLoading(loader.value) {
                                loader.value.client?.urlProtocol(loader.value, didLoad: chunk)
                            }
                        },
                        {
                            stop.ifLoading(loader.value) {
                                loader.value.client?.urlProtocolDidFinishLoading(loader.value)
                            }
                        }
                    )
                }
                streamTask.withLock { $0 = task }
                if stop.isStopped {
                    task.cancel()
                }
            }
        }

        override func stopLoading() {
            stop.stop()
            let task = streamTask.withLock { t -> Task<Void, Never>? in
                defer { t = nil }
                return t
            }
            task?.cancel()
            let callback = onStop.withLock { cb -> (@Sendable () -> Void)? in
                defer { cb = nil }
                return cb
            }
            callback?()
        }
    }

    private func streamingConfiguration(key: String) -> URLSessionConfiguration {
        let configuration = HTTPClientTransport.defaultConfiguration
        configuration.protocolClasses = [KeyedStreamingURLProtocol.self]
        configuration.httpAdditionalHeaders = [KeyedStreamingURLProtocol.sessionKeyHeader: key]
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
            if object["method"] == .string(InitializedNotification.name) {
                return Self.reply(request, status: 202)
            }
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
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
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

    @Test(
        "Standalone GET waits until notifications/initialized completes",
        arguments: [false, true])
    func standaloneGETOpensAfterInitializedNotification(explicitVersion: Bool) async throws {
        struct RecordedGet: Sendable {
            let afterInitialized: Bool
            let version: String?
            let sessionID: String?
        }
        let key = UUID().uuidString
        let initializedAccepted = Mutex(false)
        let initializedHeaders = Mutex<(version: String?, sessionID: String?)?>(nil)
        let events = Mutex<[String]>([])
        let gets = Mutex<[RecordedGet]>([])
        let listChangedReceived = Mutex(false)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let ready = initializedAccepted.withLock { $0 }
                gets.withLock {
                    $0.append(
                        .init(
                            afterInitialized: ready,
                            version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion),
                            sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)))
                }
                if !ready {
                    events.withLock { $0.append("GET before initialized") }
                    return Self.reply(request, status: 404)
                }
                events.withLock { $0.append("GET after initialized") }
                let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
                return Self.reply(
                    request,
                    status: 200,
                    data: Data("retry: 60000\ndata: \(notification)\n\n".utf8),
                    headers: [HTTPHeaderName.contentType: "text/event-stream"])
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                events.withLock { $0.append("POST initialize") }
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "strict-session"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                events.withLock { $0.append("POST notifications/initialized start") }
                initializedHeaders.withLock {
                    $0 = (
                        version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion),
                        sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
                    )
                }
                // Hold the initialized response briefly so a racy GET opened on
                // initialize or didNegotiate arrives before 202 is returned.
                try await Task.sleep(for: .milliseconds(150))
                initializedAccepted.withLock { $0 = true }
                events.withLock { $0.append("POST notifications/initialized 202") }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60),
            protocolVersion: explicitVersion ? Version.v2025_11_25 : nil)
        let client = Client(info: .init(name: "strict", version: "1"), configuration: .handshake)
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            listChangedReceived.withLock { $0 = true }
        }
        try await withCleanup {
            _ = try await client.connect(transport: transport)
            #expect(
                await eventually {
                    listChangedReceived.withLock { $0 }
                        || gets.withLock { $0.contains { !$0.afterInitialized } }
                })
        } cleanup: {
            await client.disconnect()
        }

        let headers = try #require(initializedHeaders.withLock { $0 })
        #expect(headers.version == Version.v2025_11_25)
        #expect(headers.sessionID == "strict-session")
        #expect(listChangedReceived.withLock { $0 })
        #expect(
            events.withLock { $0 }.prefix(4)
                == [
                    "POST initialize",
                    "POST notifications/initialized start",
                    "POST notifications/initialized 202",
                    "GET after initialized",
                ])
        let firstGet = try #require(gets.withLock { $0 }.first)
        #expect(firstGet.afterInitialized)
        #expect(firstGet.version == Version.v2025_11_25)
        #expect(firstGet.sessionID == "strict-session")
    }

    @Test("Standalone GET opens promptly after notifications/initialized even without a session ID")
    func standaloneGETOpensAfterSessionlessInitializedNotification() async throws {
        let key = UUID().uuidString
        let initializedAccepted = Mutex(false)
        let gets = Mutex<[Bool]>([])
        let listChangedReceived = Mutex(false)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let ready = initializedAccepted.withLock { $0 }
                gets.withLock { $0.append(ready) }
                if !ready { return Self.reply(request, status: 404) }
                let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
                return Self.reply(
                    request,
                    status: 200,
                    data: Data("retry: 60000\ndata: \(notification)\n\n".utf8),
                    headers: [HTTPHeaderName.contentType: "text/event-stream"])
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(request, data: try Self.response(object["id"] ?? .null, result: Self.initializeResult))
            }
            if object["method"] == .string(InitializedNotification.name) {
                try await Task.sleep(for: .milliseconds(100))
                initializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        // Long timeout: GET must wake from notifications/initialized, not from the timeout.
        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60))
        let client = Client(info: .init(name: "sessionless-hs", version: "1"), configuration: .handshake)
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            listChangedReceived.withLock { $0 = true }
        }
        try await withCleanup {
            _ = try await client.connect(transport: transport)
            #expect(await eventually { listChangedReceived.withLock { $0 } })
        } cleanup: {
            await client.disconnect()
        }

        #expect(gets.withLock { $0 }.first == true)
    }

    @Test("Direct caller omitting notifications/initialized still opens GET after sessionIDWaitTimeout")
    func standaloneGETProceedsAfterTimeoutWhenInitializedNotSent() async throws {
        let key = UUID().uuidString
        let gets = Mutex<[(version: String?, sessionID: String?)]>([])

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                gets.withLock {
                    $0.append(
                        (
                            version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion),
                            sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
                        ))
                }
                return Self.reply(request, status: 405)
            }
            return Self.reply(
                request,
                data: try Self.response(1, result: Self.initializeResult),
                headers: [HTTPHeaderName.sessionID: "direct-session"])
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(100))
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            #expect(await eventually { gets.withLock { $0.count == 1 } })
        } cleanup: {
            await transport.disconnect()
        }

        let firstGet = try #require(gets.withLock { $0 }.first)
        #expect(firstGet.version == Version.v2025_11_25)
        #expect(firstGet.sessionID == "direct-session")
    }

    @Test("Pre-initialization GET 405 on explicit handshake revision recovers after notifications/initialized")
    func standaloneGETRecoversAfterPreInitialization405() async throws {
        let key = UUID().uuidString
        let initializedAccepted = Mutex(false)
        let preInitGetSeen = Mutex(false)
        let postInitGetSessions = Mutex<[String?]>([])
        let listChangedReceived = Locked(false)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let ready = initializedAccepted.withLock { $0 }
                if !ready {
                    preInitGetSeen.withLock { $0 = true }
                    return Self.reply(request, status: 405)
                }
                postInitGetSessions.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
                let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
                return Self.reply(
                    request,
                    status: 200,
                    data: Data("retry: 60000\ndata: \(notification)\n\n".utf8),
                    headers: [HTTPHeaderName.contentType: "text/event-stream"])
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "recovered-session"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                initializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let log = CapturingLogHandler(minimumLevel: .debug)
        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(30),
            protocolVersion: Version.v2025_11_25,
            logger: Logger(label: "mcp.test.preinit-405") { _ in log })
        try await withCleanup {
            try await transport.connect()
            // Wait for the pre-initialization GET to time out, receive 405, and fully exit its loop.
            #expect(
                await eventually {
                    preInitGetSeen.withLock { $0 }
                        && log.messages.contains { $0.contains("SSE retry loop exited") }
                })
            // Now complete the handshake; standalone SSE must restart and deliver events.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            let stream = await transport.receive()
            let reader = Task {
                for try await data in stream {
                    if String(decoding: data, as: UTF8.self).contains("notifications/tools/list_changed") {
                        listChangedReceived.withLock { $0 = true }
                        break
                    }
                }
            }
            #expect(await eventually { listChangedReceived.withLock { $0 } })
            reader.cancel()
        } cleanup: {
            await transport.disconnect()
        }

        #expect(postInitGetSessions.withLock { $0 }.first == "recovered-session")
    }

    @Test("Standalone GET stays parked while POST notifications/initialized is in flight past sessionIDWaitTimeout")
    func standaloneGETWaitsWhileInitializedNotificationIsInFlight() async throws {
        let key = UUID().uuidString
        let gate = AuthorizerGate()
        let modifierEntered = Mutex(false)
        let initializedAccepted = Mutex(false)
        let gets = Mutex<[Bool]>([])
        let log = CapturingLogHandler(minimumLevel: .debug)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let ready = initializedAccepted.withLock { $0 }
                gets.withLock { $0.append(ready) }
                return Self.reply(request, status: ready ? 405 : 404)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "inflight-session"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                initializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(50),
            requestModifier: { request in
                if let body = request.httpBody,
                    String(decoding: body, as: UTF8.self).contains("notifications/initialized")
                {
                    modifierEntered.withLock { $0 = true }
                    await gate.wait()
                }
            },
            logger: Logger(label: "mcp.test.inflight-initialized") { _ in log })

        var sendInitialized: Task<Void, any Error>?
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            sendInitialized = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            // Wait until POST notifications/initialized is confirmed in flight inside requestModifier.
            #expect(await eventually { modifierEntered.withLock { $0 } })
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // Wait until the GET task has actually suspended on initializedInFlightSignal.
            #expect(await eventually { await transport.initializedInFlightWaitingCount == 1 })
            #expect(!log.messages.contains { $0.contains("SSE stream will proceed anyway.") })
            #expect(gets.withLock { $0 }.isEmpty)
            await gate.open()
            try await sendInitialized?.value
            #expect(await eventually { gets.withLock { !$0.isEmpty } })
        } cleanup: {
            await gate.open()
            sendInitialized?.cancel()
            await transport.disconnect()
        }

        #expect(gets.withLock { $0 } == [true])
    }

    @Test("Standalone GET stays parked across 401 retry and 500 failure on notifications/initialized")
    func standaloneGETWaitsThroughInitializedAuthRetryAndIgnores500() async throws {
        final class RetryOnceAuthorizer: HTTPClientAuthorizer {
            let token = Mutex("stale")
            var maximumAuthorizationAttempts: Int { 3 }
            func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
                ["Authorization": "Bearer \(token.withLock { $0 })"]
            }
            func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws -> HTTPChallengeResult {
                token.withLock { $0 = "fresh" }
                return .retry
            }
        }

        // Case 1: 401 challenge on notifications/initialized retries to 202; GET must not fire before 202.
        do {
            let key = UUID().uuidString
            let initializedAttempts = Locked(0)
            let initializedAccepted = Locked(false)
            let gets = Locked<[Bool]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let ready = initializedAccepted.withLock { $0 }
                    gets.withLock { $0.append(ready) }
                    return Self.reply(request, status: ready ? 405 : 404)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "auth-session"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    let attempt = initializedAttempts.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        return Self.reply(
                            request,
                            status: 401,
                            headers: ["WWW-Authenticate": "Bearer"])
                    }
                    try await Task.sleep(for: .milliseconds(80))
                    initializedAccepted.withLock { $0 = true }
                    return Self.reply(request, status: 202)
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                authorizer: RetryOnceAuthorizer())
            let client = Client(info: .init(name: "auth-retry", version: "1"), configuration: .handshake)
            try await withCleanup {
                _ = try await client.connect(transport: transport)
                #expect(await eventually { gets.withLock { !$0.isEmpty } })
            } cleanup: {
                await client.disconnect()
            }

            #expect(initializedAttempts.withLock { $0 } == 2)
            #expect(gets.withLock { $0 } == [true])
        }

        // Case 2: 500 on notifications/initialized must not transition handshakeState or wake GET.
        do {
            let key = UUID().uuidString
            let gets = Locked(0)
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    gets.withLock { $0 += 1 }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "err-session"])
                }
                return Self.reply(request, status: 500)
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.init-500") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Starting SSE retry loop") } })
                await #expect(throws: MCPError.self) {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                }
                #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(gets.withLock { $0 } == 0)
            } cleanup: {
                await transport.disconnect()
            }
        }
    }

    @Test("Handshake state resets on stateless switch and 404 session expiry")
    func handshakeStateResetsOnStatelessSwitchAndSessionExpiry() async throws {
        // Case 1: initialized -> 2026-07-28 -> 2025-11-25 must wait for a new session instead of opening GET with nil session ID.
        do {
            let key = UUID().uuidString
            let sessionCounter = Locked(0)
            let getSessions = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getSessions.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(request, status: 202)
                }
                let n = sessionCounter.withLock {
                    $0 += 1
                    return $0
                }
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "sess-\(n)"])
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.stateless-reset") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0.count == 1 } })

                // Switch to stateless and back to handshake: GET must stay parked until re-initialized.
                await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Waiting for session initialization") } })
                #expect(getSessions.withLock { $0 } == ["sess-1"])

                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                #expect(await eventually {
                    log.messages.filter { $0.contains("Starting SSE retry loop") }.count >= 2
                })
                #expect(getSessions.withLock { $0 } == ["sess-1"])

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0.count == 2 } })
            } cleanup: {
                await transport.disconnect()
            }

            #expect(getSessions.withLock { $0 } == ["sess-1", "sess-2"])
        }

        // Case 2: 404 session expiry resets handshake state and re-initialization restarts GET with the new session ID.
        do {
            let key = UUID().uuidString
            let sessionCounter = Locked(0)
            let getSessions = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getSessions.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    let n = sessionCounter.withLock {
                        $0 += 1
                        return $0
                    }
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "exp-\(n)"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(request, status: 202)
                }
                return Self.reply(request, status: 404)
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.expiry-reset") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0.count == 1 } })

                // Expire the session via POST 404.
                await #expect(throws: MCPError.self) {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
                }
                #expect(await transport.sessionID == nil)

                // Re-negotiating without a new session must not open GET with nil session ID.
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Waiting for session initialization") } })
                #expect(getSessions.withLock { $0 } == ["exp-1"])

                try await transport.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{}}"#.utf8))
                #expect(await eventually {
                    log.messages.filter { $0.contains("Starting SSE retry loop") }.count >= 2
                })
                #expect(getSessions.withLock { $0 } == ["exp-1"])

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0.count == 2 } })
            } cleanup: {
                await transport.disconnect()
            }

            #expect(getSessions.withLock { $0 } == ["exp-1", "exp-2"])
        }
    }

    @Test("Pre-negotiation notifications/initialized on 2026-07-28 fallback opens GET immediately at didNegotiate")
    func preNegotiationInitializedNotificationWakesGETOnHandshakeFallback() async throws {
        let key = UUID().uuidString
        let getSessions = Mutex<[String?]>([])

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getSessions.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "fb-session"])
            }
            return Self.reply(request, status: 202)
        }

        // Long timeout: GET must open immediately on didNegotiate via .initialized, not after 60s.
        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60),
            protocolVersion: Version.v2026_07_28)
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(getSessions.withLock { $0 }.isEmpty)
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            #expect(await eventually { getSessions.withLock { $0.count == 1 } })
        } cleanup: {
            await transport.disconnect()
        }

        #expect(getSessions.withLock { $0 } == ["fb-session"])
    }

    @Test("In-flight pre-initialization GET receiving 405 after notifications/initialized does not kill standalone stream")
    func inFlightPreInitGET405DuringInitializedDoesNotKillStandaloneStream() async throws {
        let key = UUID().uuidString
        let preInitGate = AuthorizerGate()
        let preInitEntered = Mutex(false)
        let initializedAccepted = Mutex(false)
        let postInitSessions = Mutex<[String?]>([])
        let listChangedReceived = Locked(false)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let ready = initializedAccepted.withLock { $0 }
                if !ready {
                    preInitEntered.withLock { $0 = true }
                    // Hold the pre-initialization GET headers until after notifications/initialized finishes.
                    await preInitGate.wait()
                    return Self.reply(request, status: 405)
                }
                postInitSessions.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
                let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
                return Self.reply(
                    request,
                    status: 200,
                    data: Data("retry: 60000\ndata: \(notification)\n\n".utf8),
                    headers: [HTTPHeaderName.contentType: "text/event-stream"])
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "inflight-405-session"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                initializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(20),
            protocolVersion: Version.v2025_11_25)
        try await withCleanup {
            try await transport.connect()
            // Wait until the pre-initialization GET is in flight awaiting response headers.
            #expect(await eventually { preInitEntered.withLock { $0 } })
            // Complete the handshake while that pre-init GET is still in flight.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            // Release the stale pre-init GET with 405; the replacement stream must stay alive and deliver events.
            await preInitGate.open()
            let stream = await transport.receive()
            let reader = Task {
                for try await data in stream {
                    if String(decoding: data, as: UTF8.self).contains("notifications/tools/list_changed") {
                        listChangedReceived.withLock { $0 = true }
                        break
                    }
                }
            }
            #expect(await eventually { listChangedReceived.withLock { $0 } })
            reader.cancel()
        } cleanup: {
            await preInitGate.open()
            await transport.disconnect()
        }

        #expect(postInitSessions.withLock { $0 }.first == "inflight-405-session")
    }

    @Test("Cancelling a stream task parked on in-flight notifications/initialized does not spin or poison the next stream")
    func cancelledWaitOnInFlightInitializedDoesNotSpinOrPoisonNextStream() async throws {
        let key = UUID().uuidString
        let firstGate = AuthorizerGate()
        let firstModifierEntered = Mutex(false)
        let sessionCounter = Mutex(0)
        let getSessions = Mutex<[String?]>([])
        let log = CapturingLogHandler(minimumLevel: .debug)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getSessions.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                let n = sessionCounter.withLock {
                    $0 += 1
                    return $0
                }
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "gen-\(n)"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(30),
            requestModifier: { request in
                if let body = request.httpBody,
                    String(decoding: body, as: UTF8.self).contains("notifications/initialized")
                {
                    let isFirst = firstModifierEntered.withLock { entered -> Bool in
                        if !entered {
                            entered = true
                            return true
                        }
                        return false
                    }
                    if isFirst {
                        await firstGate.wait()
                    }
                }
            },
            logger: Logger(label: "mcp.test.cancel-inflight-signal") { _ in log })

        var firstInitialized: Task<Void, any Error>?
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            firstInitialized = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            #expect(await eventually { firstModifierEntered.withLock { $0 } })
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // Wait until generation 1 is actually suspended on initializedInFlightSignal.
            #expect(await eventually { await transport.initializedInFlightWaitingCount == 1 })
            #expect(!log.messages.contains { $0.contains("SSE stream will proceed anyway.") })
            // Cancel generation 1 via stateless switch and start generation 2 while firstInitialized is still blocked.
            await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // Complete a fresh handshake; generation 2 must not spin and must open GET cleanly with gen-2.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await eventually { getSessions.withLock { $0.contains("gen-2") } })
            await firstGate.open()
            _ = await firstInitialized?.result
        } cleanup: {
            await firstGate.open()
            firstInitialized?.cancel()
            await transport.disconnect()
        }

        // Verify no spin loop occurred.
        let loopIterations = log.messages.filter { $0.contains("SSE retry loop iteration") }.count
        #expect(loopIterations <= 4)
        #expect(getSessions.withLock { $0 }.contains("gen-2"))
    }

    @Test("Pre-initialize standalone GET logs a single timeout warning when notifications/initialized is omitted")
    func preInitializeStreamingTaskLogsSingleTimeoutWhenInitializedOmitted() async throws {
        let key = UUID().uuidString
        let gets = Mutex<[String?]>([])
        let log = CapturingLogHandler(minimumLevel: .debug)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                gets.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
                return Self.reply(request, status: 405)
            }
            return Self.reply(
                request,
                data: try Self.response(1, result: Self.initializeResult),
                headers: [HTTPHeaderName.sessionID: "single-timeout-sess"])
        }

        let sleepCount = Mutex(0)
        let firstWaitEntered = Mutex(false)
        let firstWaitGate = HTTPClientTransport.SessionIDSignal()
        let sleeper = AsyncSleeper(
            now: { ContinuousClock.now },
            sleepUntil: { _ in },
            sleepFor: { _ in
                let call = sleepCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    // Hold the initial sessionIDSignal wait open until POST initialize wakes and cancels it.
                    firstWaitEntered.withLock { $0 = true }
                    if await firstWaitGate.wait(timeout: nil) == .cancelled {
                        throw CancellationError()
                    }
                }
                // Let the subsequent awaitingInitializedSignal wait expire deterministically.
            },
            wallClock: { Date() },
            randomUnit: { 0.5 })

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60),
            protocolVersion: Version.v2025_11_25,
            logger: Logger(label: "mcp.test.single-timeout") { _ in log })
        await transport.setSleeper(sleeper)
        try await withCleanup {
            try await transport.connect()
            // Guarantee the pre-init GET task is parked on sessionIDSignal before sending initialize.
            #expect(await eventually { firstWaitEntered.withLock { $0 } })
            // Send initialize while parked on sessionIDSignal, then omit notifications/initialized.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            #expect(await eventually { gets.withLock { $0.count == 1 } })
        } cleanup: {
            firstWaitGate.signal()
            await transport.disconnect()
        }

        let timeoutWarnings = log.messages.filter { $0.contains("Timeout waiting") }
        #expect(timeoutWarnings.count == 1)
        #expect(timeoutWarnings.first?.contains("Timeout waiting for notifications/initialized") == true)
        #expect(gets.withLock { $0 } == ["single-timeout-sess"])
    }

    @Test("sessionIDWaitTimeout: .zero opens standalone GET immediately even while notifications/initialized is in flight")
    func zeroSessionIDWaitTimeoutOpensGETImmediatelyWithInFlightInitialized() async throws {
        let key = UUID().uuidString
        let gate = AuthorizerGate()
        let modifierEntered = Mutex(false)
        let gets = Mutex(0)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                gets.withLock { $0 += 1 }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "zero-timeout-sess"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .zero,
            requestModifier: { request in
                if let body = request.httpBody,
                    String(decoding: body, as: UTF8.self).contains("notifications/initialized")
                {
                    modifierEntered.withLock { $0 = true }
                    await gate.wait()
                }
            })

        var sendInitialized: Task<Void, any Error>?
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            sendInitialized = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            #expect(await eventually { modifierEntered.withLock { $0 } })
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // Zero timeout must open GET immediately without waiting on the blocked notifications/initialized.
            #expect(await eventually { gets.withLock { $0 >= 1 } })
            await gate.open()
            try await sendInitialized?.value
        } cleanup: {
            await gate.open()
            sendInitialized?.cancel()
            await transport.disconnect()
        }
    }

    @Test("Standalone GET held in requestModifier defers when initialize arrives, while POST SSE resumption is not deferred")
    func standaloneGETDeferredInRequestModifierAndPostSSEResumptionNotDeferred() async throws {
        // Case 1: standalone GET held in requestModifier defers cleanly once initialize arrives.
        do {
            let key = UUID().uuidString
            let getGate = AuthorizerGate()
            let getModifierEntered = Locked(false)
            let initializedAccepted = Locked(false)
            let gets = Locked<[(afterInitialized: Bool, sessionID: String?)]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let ready = initializedAccepted.withLock { $0 }
                    gets.withLock {
                        $0.append((ready, request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)))
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string("ping") {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: .object([:])),
                        headers: [HTTPHeaderName.sessionID: "pre-sess"])
                }
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "deferred-sess"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    initializedAccepted.withLock { $0 = true }
                    return Self.reply(request, status: 202)
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                requestModifier: { request in
                    if request.httpMethod == "GET" {
                        let hold = getModifierEntered.withLock { entered -> Bool in
                            if !entered {
                                entered = true
                                return true
                            }
                            return false
                        }
                        if hold {
                            await getGate.wait()
                        }
                    }
                },
                logger: Logger(label: "mcp.test.deferred-get") { _ in log })

            try await withCleanup {
                try await transport.connect()
                // Wake the initial sessionIDSignal via a non-initialize POST so GET enters requestModifier immediately.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#.utf8))
                #expect(await eventually { getModifierEntered.withLock { $0 } })
                // Complete initialize while GET is suspended in requestModifier, then release GET.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await getGate.open()
                // finishEventStreamRequest must defer GET instead of sending it on the wire.
                #expect(
                    await eventually {
                        log.messages.contains { $0.contains("Deferring standalone GET until notifications/initialized completes") }
                    })
                #expect(gets.withLock { $0 }.isEmpty)
                // Now complete notifications/initialized; deferred GET must fire promptly with the session ID.
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { gets.withLock { $0.count == 1 } })
            } cleanup: {
                await getGate.open()
                await transport.disconnect()
            }

            let first = try #require(gets.withLock { $0 }.first)
            #expect(first.afterInitialized)
            #expect(first.sessionID == "deferred-sess")
        }

        // Case 2: POST initialize SSE stream resumption (isStandalone == false) must not be deferred while .awaitingInitialized.
        do {
            let key = UUID().uuidString
            let resumedEventIDs = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let eventID = request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID)
                    resumedEventIDs.withLock { $0.append(eventID) }
                    if eventID == "prime-1" {
                        let initJSON = String(
                            decoding: try Self.response(1, result: Self.initializeResult), as: UTF8.self)
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("id: resp-1\ndata: \(initJSON)\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                // Primed SSE response to POST initialize that closes before the JSON-RPC response.
                return Self.reply(
                    request,
                    status: 200,
                    data: Data("id: prime-1\nretry: 10\ndata: \n\n".utf8),
                    headers: [
                        HTTPHeaderName.contentType: "text/event-stream",
                        HTTPHeaderName.sessionID: "resumed-init-sess",
                    ])
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60))
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                var iterator = await transport.receive().makeAsyncIterator()
                let received = try await iterator.next()
                #expect(received != nil)
                #expect(String(decoding: received ?? Data(), as: UTF8.self).contains("legacy"))
            } cleanup: {
                await transport.disconnect()
            }

            #expect(resumedEventIDs.withLock { $0 } == ["prime-1"])
        }
    }

    @Test("Standalone GET re-checks handshake readiness after reconnect backoff sleep")
    func standaloneGETWaitsAfterBackoffSleepWhenInitializeCompletes() async throws {
        let key = UUID().uuidString
        let getCount = Mutex(0)
        let subsequentGets = Mutex<[(afterInitialized: Bool, sessionID: String?)]>([])
        let initializedAccepted = Mutex(false)
        let log = CapturingLogHandler(minimumLevel: .debug)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let n = getCount.withLock {
                    $0 += 1
                    return $0
                }
                if n == 1 {
                    return Self.reply(
                        request,
                        status: 200,
                        data: Data("retry: 2000\n\n".utf8),
                        headers: [HTTPHeaderName.contentType: "text/event-stream"])
                }
                let ready = initializedAccepted.withLock { $0 }
                subsequentGets.withLock {
                    $0.append((ready, request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)))
                }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string("ping") {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: .object([:])),
                    headers: [HTTPHeaderName.sessionID: "pre-backoff-sess"])
            }
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "backoff-sess"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                initializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let backoffEntered = Mutex(false)
        let backoffGate = HTTPClientTransport.SessionIDSignal()
        let sleeper = AsyncSleeper(
            now: { ContinuousClock.now },
            sleepUntil: { _ in },
            sleepFor: { duration in
                if duration == .milliseconds(2000) {
                    backoffEntered.withLock { $0 = true }
                    if await backoffGate.wait(timeout: nil) == .cancelled {
                        throw CancellationError()
                    }
                } else {
                    try await Task.sleep(for: AsyncSleeper.clamp(duration))
                }
            },
            wallClock: { Date() },
            randomUnit: { 0.5 })

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60),
            protocolVersion: Version.v2025_11_25,
            logger: Logger(label: "mcp.test.backoff-wait") { _ in log })
        await transport.setSleeper(sleeper)
        try await withCleanup {
            try await transport.connect()
            // Wake the first GET immediately via a non-initialize POST so it closes and enters reconnect backoff sleep.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#.utf8))
            #expect(await eventually { backoffEntered.withLock { $0 } })
            // Complete initialize while deterministically paused in backoff sleep, then release backoff.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            backoffGate.signal()
            // Wait for the backoff sleep to finish ("Wait complete, reconnecting now").
            #expect(
                await eventually {
                    log.messages.contains { $0.contains("Wait complete, reconnecting now") }
                })
            #expect(getCount.withLock { $0 } == 1)
            // Now send notifications/initialized; GET must proceed with the session ID.
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await eventually { getCount.withLock { $0 == 2 } })
        } cleanup: {
            backoffGate.signal()
            await transport.disconnect()
        }

        let recorded = subsequentGets.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded.first?.afterInitialized == true)
        #expect(recorded.first?.sessionID == "backoff-sess")
        #expect(!log.messages.contains { $0.contains("Deferring standalone GET") })
        #expect(log.messages.filter { $0.contains("Calling connectToEventStream") }.count == 2)
    }

    @Test("disconnect() exits standalone GET loop promptly while parked on awaitingInitialized or initializedInFlight")
    func disconnectWhileParkedOnInitializationSignalsExitsPromptly() async throws {
        // Case 1: parked on awaitingInitializedSignal.
        do {
            let key = UUID().uuidString
            let log = CapturingLogHandler(minimumLevel: .debug)
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" { return Self.reply(request, status: 405) }
                return Self.reply(
                    request,
                    data: try Self.response(1, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "disc-await"])
            }
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.disc-await") { _ in log })
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            #expect(await eventually { log.messages.contains { $0.contains("Starting SSE retry loop") } })
            await transport.disconnect()
            #expect(await eventually { log.messages.contains { $0.contains("SSE retry loop exited") } })
        }

        // Case 2: parked on initializedInFlightSignal.
        do {
            let key = UUID().uuidString
            let gate = AuthorizerGate()
            let modifierEntered = Locked(false)
            let log = CapturingLogHandler(minimumLevel: .debug)
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" { return Self.reply(request, status: 405) }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "disc-inflight"])
                }
                return Self.reply(request, status: 202)
            }
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .milliseconds(30),
                requestModifier: { request in
                    if let body = request.httpBody,
                        String(decoding: body, as: UTF8.self).contains("notifications/initialized")
                    {
                        modifierEntered.withLock { $0 = true }
                        await gate.wait()
                    }
                },
                logger: Logger(label: "mcp.test.disc-inflight") { _ in log })
            var sendInitialized: Task<Void, any Error>?
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                sendInitialized = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                }
                #expect(await eventually { modifierEntered.withLock { $0 } })
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { await transport.initializedInFlightWaitingCount == 1 })
                #expect(!log.messages.contains { $0.contains("SSE stream will proceed anyway.") })
                await transport.disconnect()
                #expect(await eventually { log.messages.contains { $0.contains("SSE retry loop exited") } })
            } cleanup: {
                await gate.open()
                sendInitialized?.cancel()
                await transport.disconnect()
            }
        }
    }

    @Test("Healthy 200 OK standalone GET for current session is not torn down on notifications/initialized")
    func healthyStandaloneGETIsNotTornDownOnInitialized() async throws {
        // Case 1: GET accepted with 200 OK for the current session under sessionIDWaitTimeout: .zero stays alive.
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getSessions.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    return Self.reply(
                        request,
                        status: 200,
                        data: Data("retry: 60000\n\n".utf8),
                        headers: [HTTPHeaderName.contentType: "text/event-stream"])
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "healthy-get-sess"])
                }
                if object["method"] == .string("ping") {
                    return Self.reply(request, data: try Self.response(object["id"] ?? .null, result: .object([:])))
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .zero,
                logger: Logger(label: "mcp.test.healthy-get-kept") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                // Wait until GET #1 has been accepted with 200 OK and entered its 60s reconnect sleep.
                #expect(
                    await eventually {
                        log.messages.contains { $0.contains("Waiting before SSE reconnection") }
                    })
                // Completing notifications/initialized must not cancel generation 1 or open a second GET.
                let generationBefore = await transport.standaloneStreamGeneration
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
                #expect(getSessions.withLock { $0 } == ["healthy-get-sess"])
                #expect(log.messages.filter { $0.contains("Starting SSE retry loop") }.count == 1)
                #expect(!log.messages.contains { $0.contains("SSE retry loop exited") })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 2: Pre-initialize 200 OK GET sent without a session ID is still replaced on notifications/initialized.
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    if count == 1 {
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "post-init-sess"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .zero,
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.preinit-get-replaced") { _ in log })
            try await withCleanup {
                try await transport.connect()
                #expect(
                    await eventually {
                        log.messages.contains { $0.contains("Waiting before SSE reconnection") }
                    })
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0.count == 2 } })
            } cleanup: {
                await transport.disconnect()
            }

            #expect(getSessions.withLock { $0 } == [nil, "post-init-sess"])
        }
    }

    @Test("Stale notifications/initialized reply from an expired session does not mark a newer session initialized")
    func staleInitializedReplyFromExpiredSessionDoesNotMarkNewSessionInitialized() async throws {
        let key = UUID().uuidString
        let staleInitGate = AuthorizerGate()
        let staleInitEntered = Mutex(false)
        let sessionCounter = Mutex(0)
        let newInitializedAccepted = Mutex(false)
        let gets = Mutex<[(afterNewInitialized: Bool, sessionID: String?)]>([])
        let log = CapturingLogHandler(minimumLevel: .debug)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let ready = newInitializedAccepted.withLock { $0 }
                gets.withLock {
                    $0.append((ready, request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)))
                }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            let sentSession = request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
            if object["method"] == .string(Initialize.name) {
                let n = sessionCounter.withLock {
                    $0 += 1
                    return $0
                }
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "sess-\(n)"])
            }
            if object["method"] == .string("ping"), sentSession == "sess-1" {
                return Self.reply(request, status: 404)
            }
            if object["method"] == .string(InitializedNotification.name) {
                if sentSession == "sess-1" {
                    staleInitEntered.withLock { $0 = true }
                    await staleInitGate.wait()
                    return Self.reply(
                        request,
                        status: 202,
                        headers: [HTTPHeaderName.sessionID: "stale-rotated-sess"])
                }
                newInitializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60),
            logger: Logger(label: "mcp.test.stale-initialized") { _ in log })

        var staleInitialized: Task<Void, any Error>?
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            // Start notifications/initialized for sess-1 and hold its 202 response on the server side.
            staleInitialized = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            #expect(await eventually { staleInitEntered.withLock { $0 } })
            // Expire sess-1 via 404 and establish a newer session (sess-2) awaiting notifications/initialized.
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
            }
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            #expect(await eventually { log.messages.contains { $0.contains("Starting SSE retry loop") } })
            // Let the stale sess-1 notifications/initialized 202 arrive; it must not mark sess-2 initialized
            // or overwrite sess-2 with the stale Mcp-Session-Id.
            await staleInitGate.open()
            try await staleInitialized?.value
            #expect(await transport.sessionID == "sess-2")
            #expect(log.messages.contains("Ignoring Mcp-Session-Id on a stale notifications/initialized reply"))
            #expect(log.messages.contains("Ignoring stale notifications/initialized reply from an earlier handshake"))
            #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
            #expect(gets.withLock { $0 }.isEmpty)
            // Now complete sess-2's own notifications/initialized; standalone GET must open for sess-2.
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await eventually { gets.withLock { $0.count == 1 } })
        } cleanup: {
            await staleInitGate.open()
            staleInitialized?.cancel()
            await transport.disconnect()
        }

        let recorded = gets.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded.first?.afterNewInitialized == true)
        #expect(recorded.first?.sessionID == "sess-2")
    }

    @Test("SessionIDSignal per-waiter cancellation and timeout do not poison other or subsequent waiters")
    func sessionIDSignalPerWaiterCancellationAndTimeoutDoNotPoisonOtherWaiters() async throws {
        let signal = HTTPClientTransport.SessionIDSignal()

        // Start three concurrent waiters on the same signal.
        let waiter1 = Task { await signal.wait(timeout: .seconds(60)) }
        let waiter2 = Task { await signal.wait(timeout: .seconds(60)) }
        let waiter3 = Task { await signal.wait(timeout: nil) }

        // Wait until all three waiters are suspended in withCheckedContinuation before cancelling waiter1.
        #expect(await eventually { signal.waitingCount == 3 })
        waiter1.cancel()
        #expect(await waiter1.value == .cancelled)
        #expect(signal.waitingCount == 2)

        // A waiter with a short timeout must still time out rather than see a poisoned signal.
        let timedOut1 = await signal.wait(timeout: .milliseconds(50))
        #expect(timedOut1 == .timedOut)

        // Timing out one waiter must likewise not poison subsequent waiters.
        let timedOut2 = await signal.wait(timeout: .milliseconds(50))
        #expect(timedOut2 == .timedOut)

        // Calling signal() resumes all remaining active waiters and all future waiters with .signalled.
        signal.signal()
        #expect(await waiter2.value == .signalled)
        #expect(await waiter3.value == .signalled)
        #expect(await signal.wait(timeout: .zero) == .signalled)
        #expect(await signal.wait(timeout: nil) == .signalled)
    }

    @Test("Session ID assignment or rotation on notifications/initialized still wakes standalone GET promptly")
    func sessionIDAssignmentAndRotationOnInitializedWakesStandaloneGETPromptly() async throws {
        // Case 1: notifications/initialized assigns a new session ID (sentSessionID was nil).
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getSessions.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult))
                }
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(
                        request, status: 202, headers: [HTTPHeaderName.sessionID: "assigned-on-init"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.init-assign-sess") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(await eventually { getSessions.withLock { $0.count == 1 } })
            } cleanup: {
                await transport.disconnect()
            }

            #expect(getSessions.withLock { $0 } == ["assigned-on-init"])
        }

        // Case 2: notifications/initialized rotates an existing session ID (s1 -> s2).
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getSessions.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "init-s1"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(
                        request, status: 202, headers: [HTTPHeaderName.sessionID: "rotated-s2"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.init-rotate-sess") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(await eventually { getSessions.withLock { $0.count == 1 } })
            } cleanup: {
                await transport.disconnect()
            }

            #expect(getSessions.withLock { $0 } == ["rotated-s2"])
        }
    }

    // LoopbackHTTPServer uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("acceptStandaloneStream keeps a same-origin rotated 200 GET and replaces a cross-origin sessionless 200 GET")
        func acceptStandaloneStreamSessionRotationAndCrossOriginRedirectHandling() async throws {
            // Case 1: Same-origin 200 OK GET rotating Mcp-Session-Id (s1 -> s2) stays alive across notifications/initialized.
            do {
                let key = UUID().uuidString
                let getSessions = Locked<[String?]>([])
                let log = CapturingLogHandler(minimumLevel: .debug)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    if request.httpMethod == "GET" {
                        getSessions.withLock {
                            $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        }
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [
                                HTTPHeaderName.contentType: "text/event-stream",
                                HTTPHeaderName.sessionID: "rotated-get-s2",
                            ])
                    }
                    let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                    if object["method"] == .string(Initialize.name) {
                        return Self.reply(
                            request,
                            data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                            headers: [HTTPHeaderName.sessionID: "init-get-s1"])
                    }
                    return Self.reply(request, status: 202)
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration(key: key),
                    sessionIDWaitTimeout: .zero,
                    logger: Logger(label: "mcp.test.rotated-get-kept") { _ in log })
                try await withCleanup {
                    try await transport.connect()
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                    await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                    #expect(
                        await eventually {
                            log.messages.contains { $0.contains("Waiting before SSE reconnection") }
                        })
                    let generationBefore = await transport.standaloneStreamGeneration
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                    #expect(await transport.standaloneStreamGeneration == generationBefore)
                    #expect(await transport.sessionID == "rotated-get-s2")
                    #expect(getSessions.withLock { $0 } == ["init-get-s1"])
                } cleanup: {
                    await transport.disconnect()
                }
            }

            // Case 2: Cross-origin redirected 200 OK GET on a sessionless server is replaced on notifications/initialized.
            do {
                let origin = try LoopbackHTTPServer()
                let otherOrigin = try LoopbackHTTPServer()
                defer {
                    origin.stop()
                    otherOrigin.stop()
                }

                let initData = try Self.response(1, result: Self.initializeResult)
                let originGetCount = Locked(0)
                let otherOriginURL = "\(otherOrigin.baseURL)/mcp"
                let log = CapturingLogHandler(minimumLevel: .debug)

                origin.respond = { request in
                    if request.method == "GET" {
                        let count = originGetCount.withLock {
                            $0 += 1
                            return $0
                        }
                        if count == 1 {
                            return (302, ["Location": otherOriginURL], Data())
                        }
                        return (405, [:], Data())
                    }
                    if String(decoding: request.body, as: UTF8.self).contains(Initialize.name) {
                        return (200, [HTTPHeaderName.contentType: "application/json"], initData)
                    }
                    return (202, [:], Data())
                }
                otherOrigin.respond = { _ in
                    (200, [HTTPHeaderName.contentType: "text/event-stream"], Data("retry: 60000\n\n".utf8))
                }

                let transport = HTTPClientTransport(
                    endpoint: try #require(URL(string: "\(origin.baseURL)/mcp")),
                    sessionIDWaitTimeout: .zero,
                    logger: Logger(label: "mcp.test.cross-origin-sessionless-get") { _ in log })
                try await withCleanup {
                    try await transport.connect()
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                    await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                    #expect(
                        await eventually {
                            log.messages.contains { $0.contains("Waiting before SSE reconnection") }
                        })
                    let generationBefore = await transport.standaloneStreamGeneration
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                    #expect(await transport.standaloneStreamGeneration > generationBefore)
                    #expect(await eventually { originGetCount.withLock { $0 == 2 } })
                } cleanup: {
                    await transport.disconnect()
                }
            }
        }
    #endif

    @Test("Re-initializing clears stale in-flight notifications/initialized tokens so standalone GET does not stall")
    func reInitializeClearsStaleInFlightInitializedTokens() async throws {
        let key = UUID().uuidString
        let staleInitGate = AuthorizerGate()
        let staleInitEntered = Mutex(false)
        let sessionCounter = Mutex(0)
        let getSessions = Mutex<[String?]>([])

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getSessions.withLock {
                    $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                let n = sessionCounter.withLock {
                    $0 += 1
                    return $0
                }
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "reinit-sess-\(n)"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                staleInitEntered.withLock { $0 = true }
                await staleInitGate.wait()
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .milliseconds(100))

        var staleInitialized: Task<Void, any Error>?
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            staleInitialized = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            #expect(await eventually { staleInitEntered.withLock { $0 } })
            // Re-initialize directly without a 404 or stateless switch while session 1's notifications/initialized is stuck.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // Omit notifications/initialized for session 2; GET must open once sessionIDWaitTimeout elapses
            // rather than blocking indefinitely on session 1's stale in-flight token.
            #expect(await eventually { getSessions.withLock { $0 == ["reinit-sess-2"] } })
            await staleInitGate.open()
            _ = await staleInitialized?.result
        } cleanup: {
            await staleInitGate.open()
            staleInitialized?.cancel()
            await transport.disconnect()
        }

        #expect(getSessions.withLock { $0 } == ["reinit-sess-2"])
    }

    @Test("Pre-initialization GET 404 carrying session ID recovers after notifications/initialized")
    func standaloneGETRecoversAfterPreInitialization404WithSessionID() async throws {
        let key = UUID().uuidString
        let initializedAccepted = Mutex(false)
        let preInitGetSessions = Mutex<[String?]>([])
        let postInitGetSessions = Mutex<[String?]>([])
        let listChangedReceived = Locked(false)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                let sentSession = request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)
                let ready = initializedAccepted.withLock { $0 }
                if !ready {
                    preInitGetSessions.withLock { $0.append(sentSession) }
                    return Self.reply(request, status: 404)
                }
                postInitGetSessions.withLock { $0.append(sentSession) }
                let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
                return Self.reply(
                    request,
                    status: 200,
                    data: Data("retry: 60000\ndata: \(notification)\n\n".utf8),
                    headers: [HTTPHeaderName.contentType: "text/event-stream"])
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "recovered-404-session"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                initializedAccepted.withLock { $0 = true }
                return Self.reply(request, status: 202)
            }
            return Self.reply(request, status: 202)
        }

        let log = CapturingLogHandler(minimumLevel: .debug)
        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .zero,
            logger: Logger(label: "mcp.test.preinit-404") { _ in log })
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // Pre-initialized GET carries the initialize session ID, gets 404, and exits its loop.
            #expect(
                await eventually {
                    preInitGetSessions.withLock { $0 == ["recovered-404-session"] }
                        && log.messages.contains { $0.contains("SSE retry loop exited") }
                })
            // Completing notifications/initialized must reopen the standalone GET and deliver events.
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            let stream = await transport.receive()
            let reader = Task {
                for try await data in stream {
                    if String(decoding: data, as: UTF8.self).contains("notifications/tools/list_changed") {
                        listChangedReceived.withLock { $0 = true }
                        return
                    }
                }
            }
            defer { reader.cancel() }
            #expect(await eventually { listChangedReceived.withLock { $0 } })
            #expect(postInitGetSessions.withLock { $0 } == ["recovered-404-session"])
        } cleanup: {
            await transport.disconnect()
        }
    }

    @Test("Session ID assignment or rotation on notifications/initialized replaces a pre-ready 200 OK standalone GET")
    func sessionRotationOnInitializedReplacesPreReady200StandaloneGET() async throws {
        // Case 1: Pre-ready GET accepted for s1, then notifications/initialized rotates to s2.
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    if count == 1 {
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "rotate-s1"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(request, status: 202, headers: [HTTPHeaderName.sessionID: "rotate-s2"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .zero,
                logger: Logger(label: "mcp.test.rotate-replaces-get") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Waiting before SSE reconnection") } })
                let generationBefore = await transport.standaloneStreamGeneration
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await transport.standaloneStreamGeneration > generationBefore)
                #expect(await eventually { getSessions.withLock { $0 == ["rotate-s1", "rotate-s2"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 2: Pre-ready GET accepted for nil (no session ID on initialize), then notifications/initialized assigns s1.
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    if count == 1 {
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult))
                }
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(request, status: 202, headers: [HTTPHeaderName.sessionID: "assigned-on-init"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .zero,
                logger: Logger(label: "mcp.test.assign-replaces-get") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Waiting before SSE reconnection") } })
                let generationBefore = await transport.standaloneStreamGeneration
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await transport.standaloneStreamGeneration > generationBefore)
                #expect(await eventually { getSessions.withLock { $0 == [nil, "assigned-on-init"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }
    }

    @Test("Direct re-initialization immediately stops an open standalone GET and replaces a backoff-sleeping GET")
    func directReInitializeReplacesOpenAndBackoffStandaloneGET() async throws {
        // Case 1: Active open standalone GET from session 1 is stopped on POST initialize for session 2.
        do {
            let key = UUID().uuidString
            defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

            let getSessions = Locked<[String?]>([])
            let firstStreamStopped = Locked(false)
            let sessionCounter = Locked(0)
            let initPayload = try Self.response(1, result: Self.initializeResult)
            let initPayload2 = try Self.response(2, result: Self.initializeResult)
            let log = CapturingLogHandler(minimumLevel: .debug)

            KeyedStreamingURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    if count == 1 {
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [HTTPHeaderName.contentType: "text/event-stream"])!
                        return .holdOpen(response, Data("id: open-s1-evt\n\n".utf8)) {
                            firstStreamStopped.withLock { $0 = true }
                        }
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return .complete(response, Data())
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let n = sessionCounter.withLock {
                        $0 += 1
                        return $0
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            HTTPHeaderName.contentType: "application/json",
                            HTTPHeaderName.sessionID: "reinit-open-s\(n)",
                        ])!
                    return .complete(response, n == 1 ? initPayload : initPayload2)
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: streamingConfiguration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.reinit-open-stream") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                // Wait until session 1's standalone GET is open and reading events.
                #expect(
                    await eventually {
                        log.messages.contains { $0.contains("Stored event ID for resumability") }
                    })
                #expect(!firstStreamStopped.withLock { $0 })
                let generationBefore = await transport.standaloneStreamGeneration
                // Direct re-initialization without a 404 or stateless switch must immediately stop session 1's stream.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.standaloneStreamGeneration > generationBefore)
                #expect(await eventually { firstStreamStopped.withLock { $0 } })
                // Session 2's GET must still wait until notifications/initialized.
                #expect(getSessions.withLock { $0 } == ["reinit-open-s1"])
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0 == ["reinit-open-s1", "reinit-open-s2"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 2: Backoff-sleeping standalone GET from session 1 is replaced on notifications/initialized for session 2.
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let sessionCounter = Locked(0)
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    if count == 1 {
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    let n = sessionCounter.withLock {
                        $0 += 1
                        return $0
                    }
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "reinit-backoff-s\(n)"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.reinit-backoff-stream") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { log.messages.contains { $0.contains("Waiting before SSE reconnection") } })
                let generationBefore = await transport.standaloneStreamGeneration
                // Direct re-initialization while session 1's GET is sleeping in 60s reconnect backoff.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await transport.standaloneStreamGeneration > generationBefore)
                #expect(await eventually { getSessions.withLock { $0 == ["reinit-backoff-s1", "reinit-backoff-s2"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }
    }

    @Test("Stale pre-initialize GET reply cannot overwrite sessionID or suppress stream replacement")
    func stalePreInitializeGETReplyCannotOverwriteSessionIDOrSuppressReplacement() async throws {
        // Case 1: Stale pre-initialize GET returns 200 with Mcp-Session-Id after POST initialize.
        do {
            let key = UUID().uuidString
            let staleGetEntered = Locked(false)
            let staleGetGate = AuthorizerGate()
            let getSessions = Locked<[String?]>([])
            let initializedSentSessions = Locked<[String?]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    if count == 1 {
                        staleGetEntered.withLock { $0 = true }
                        await staleGetGate.wait()
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [
                                HTTPHeaderName.contentType: "text/event-stream",
                                HTTPHeaderName.sessionID: "stale-get-sess",
                            ])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string("ping") {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: .object([:])),
                        headers: [HTTPHeaderName.sessionID: "pre-init-sess"])
                }
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "fresh-init-sess"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    initializedSentSessions.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    return Self.reply(request, status: 202)
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.stale-preinit-get") { _ in log })
            try await withCleanup {
                try await transport.connect()
                // Start GET #1 before initialize and hold its 200 OK reply in flight.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#.utf8))
                #expect(await eventually { staleGetEntered.withLock { $0 } })
                // Complete initialize while GET #1 is in flight.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.sessionID == "fresh-init-sess")
                // Release the stale pre-initialize GET reply carrying a stale Mcp-Session-Id.
                await staleGetGate.open()
                #expect(
                    await eventually {
                        log.messages.contains { $0.contains("Deferring standalone GET until notifications/initialized completes") }
                    })
                #expect(await transport.sessionID == "fresh-init-sess")
                #expect(getSessions.withLock { $0 } == ["pre-init-sess"])
                // Completing notifications/initialized must carry fresh-init-sess and open GET #2 with it.
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0 == ["pre-init-sess", "fresh-init-sess"] } })
                #expect(initializedSentSessions.withLock { $0 } == ["fresh-init-sess"])
            } cleanup: {
                await staleGetGate.open()
                await transport.disconnect()
            }
        }

        // Case 2: Sessionless stale pre-initialize GET (nil == nil) arriving after POST initialize
        // must still be rejected and replaced on notifications/initialized.
        do {
            let key = UUID().uuidString
            let staleGetEntered = Locked(false)
            let staleGetGate = AuthorizerGate()
            let getCount = Locked(0)
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let n = getCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if n == 1 {
                        staleGetEntered.withLock { $0 = true }
                        await staleGetGate.wait()
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("retry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult))
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .zero,
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.stale-preinit-sessionless") { _ in log })
            try await withCleanup {
                try await transport.connect()
                #expect(await eventually { staleGetEntered.withLock { $0 } })
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await staleGetGate.open()
                #expect(
                    await eventually {
                        log.messages.contains { $0.contains("Deferring standalone GET until notifications/initialized completes") }
                    })
                let generationBefore = await transport.standaloneStreamGeneration
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await transport.standaloneStreamGeneration > generationBefore)
                #expect(await eventually { getCount.withLock { $0 >= 2 } })
            } cleanup: {
                await staleGetGate.open()
                await transport.disconnect()
            }
        }
    }

    @Test("Stale Last-Event-ID is cleared across handshake resets and pre-ready stream replacement")
    func staleLastEventIDIsClearedAcrossHandshakeResetsAndStreamReplacement() async throws {
        // Case 1: Session expiry (404) clears lastEventID before the new session opens GET.
        do {
            let key = UUID().uuidString
            let getHeaders = Locked<[(sessionID: String?, lastEventID: String?)]>([])
            let sessionCounter = Locked(0)
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getHeaders.withLock { records -> Int in
                        records.append((
                            request.value(forHTTPHeaderField: HTTPHeaderName.sessionID),
                            request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID),
                        ))
                        return records.count
                    }
                    if count == 1 {
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("id: stale-session-evt-1\nretry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    let n = sessionCounter.withLock {
                        $0 += 1
                        return $0
                    }
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "evt-sess-\(n)"])
                }
                if object["method"] == .string("ping") {
                    return Self.reply(request, status: 404)
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.last-event-id-reset") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { log.messages.contains { $0.contains("Waiting before SSE reconnection") } })
                // Expire session 1 via 404 and establish session 2.
                await #expect(throws: MCPError.self) {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
                }
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getHeaders.withLock { $0.count == 2 } })
            } cleanup: {
                await transport.disconnect()
            }

            let recorded = getHeaders.withLock { $0 }
            #expect(recorded.count == 2)
            #expect(recorded[0].sessionID == "evt-sess-1")
            #expect(recorded[0].lastEventID == nil)
            #expect(recorded[1].sessionID == "evt-sess-2")
            #expect(recorded[1].lastEventID == nil)
        }

        // Case 2: Pre-ready GET replaced on notifications/initialized session rotation clears lastEventID.
        do {
            let key = UUID().uuidString
            let getHeaders = Locked<[(sessionID: String?, lastEventID: String?)]>([])
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getHeaders.withLock { records -> Int in
                        records.append((
                            request.value(forHTTPHeaderField: HTTPHeaderName.sessionID),
                            request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID),
                        ))
                        return records.count
                    }
                    if count == 1 {
                        return Self.reply(
                            request,
                            status: 200,
                            data: Data("id: pre-ready-evt-1\nretry: 60000\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "evt-rot-s1"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    return Self.reply(request, status: 202, headers: [HTTPHeaderName.sessionID: "evt-rot-s2"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .zero,
                logger: Logger(label: "mcp.test.last-event-id-replace") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Waiting before SSE reconnection") } })
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getHeaders.withLock { $0.count == 2 } })
            } cleanup: {
                await transport.disconnect()
            }

            let recorded = getHeaders.withLock { $0 }
            #expect(recorded.count == 2)
            #expect(recorded[1].sessionID == "evt-rot-s2")
            #expect(recorded[1].lastEventID == nil)
        }
    }

    @Test("Pre-negotiation 2026-07-28 fallback records Mcp-Session-Id returned on notifications/initialized")
    func preNegotiationFallbackRecordsSessionIDFromInitializedNotification() async throws {
        let key = UUID().uuidString
        let getSessions = Mutex<[String?]>([])

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getSessions.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "fallback-s1"])
            }
            if object["method"] == .string(InitializedNotification.name) {
                return Self.reply(request, status: 202, headers: [HTTPHeaderName.sessionID: "fallback-s2"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            sessionIDWaitTimeout: .seconds(60),
            protocolVersion: Version.v2026_07_28)
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await transport.sessionID == "fallback-s2")
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            #expect(await eventually { getSessions.withLock { $0 == ["fallback-s2"] } })
        } cleanup: {
            await transport.disconnect()
        }
    }

    @Test("Slow 4xx application/json body on notifications/initialized is not buffered and does not wedge standalone GET")
    func slow4xxJSONBodyOnInitializedDoesNotWedgeStandaloneGET() async throws {
        let key = UUID().uuidString
        defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

        let getSessions = Mutex<[String?]>([])
        let errorBodyCancelled = Mutex(false)
        let initPayload = try Self.response(1, result: Self.initializeResult)

        KeyedStreamingURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getSessions.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }
            let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
            if bodyText.contains("\"initialize\"") {
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        HTTPHeaderName.contentType: "application/json",
                        HTTPHeaderName.sessionID: "slow-4xx-sess",
                    ])!
                return .complete(response, initPayload)
            }
            // Reply to POST notifications/initialized with 400 + application/json headers and a stalled body.
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 400, httpVersion: "HTTP/1.1",
                headerFields: [
                    HTTPHeaderName.contentType: "application/json",
                    "Content-Length": "100",
                ])!
            return .holdOpen(response, Data("{\"jsonrpc\":".utf8)) {
                errorBodyCancelled.withLock { $0 = true }
            }
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: streamingConfiguration(key: key),
            sessionIDWaitTimeout: .milliseconds(30))
        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
            // notifications/initialized must fail immediately on 400 without buffering the stalled JSON body.
            await #expect {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            } throws: { error in
                guard case .transportError(let status as HTTPStatusError) = error as? MCPError else { return false }
                return status.statusCode == 400
            }
            #expect(await eventually { errorBodyCancelled.withLock { $0 } })
            // In-flight tracking must be released so the standalone GET opens once sessionIDWaitTimeout elapses.
            #expect(await eventually { getSessions.withLock { $0 == ["slow-4xx-sess"] } })
        } cleanup: {
            await transport.disconnect()
        }
    }

    @Test("isSuccessfulInitializeResponse distinguishes matching JSON-RPC 2.0 object results from errors and malformed bodies")
    func initializePayloadClassification() {
        #expect(
            HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#.utf8),
                for: .number(1)))
        #expect(
            HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":"init-1","result":{}}"#.utf8),
                for: .string("init-1")))
        // Escaped key exercises the JSONSerialization fallback path.
        #expect(
            HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":1,"\u0072esult":{}}"#.utf8),
                for: .number(1)))
        // JSON-RPC error, mixed result+error, non-object result, wrong ID, wrong version, malformed/empty.
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"Already initialized"}}"#.utf8),
                for: .number(1)))
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-32603,"message":"both"}}"#.utf8),
                for: .number(1)))
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":1,"result":null}"#.utf8),
                for: .number(1)))
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":1,"result":[]}"#.utf8),
                for: .number(1)))
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":"1","result":{}}"#.utf8),
                for: .number(1)))
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8),
                for: .number(1)))
        #expect(
            !HTTPClientTransport.isSuccessfulInitializeResponse(
                Data(#"{"jsonrpc":"1.0","id":1,"result":{}}"#.utf8),
                for: .number(1)))
        #expect(!HTTPClientTransport.isSuccessfulInitializeResponse(Data(), for: .number(1)))
        #expect(!HTTPClientTransport.isSuccessfulInitializeResponse(Data("not json".utf8), for: .number(1)))

        // incomingRequestID requires jsonrpc == "2.0", a string method, a non-null id, and no result/error.
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"jsonrpc":"2.0","id":"srv-1","method":"ping"}"#.utf8)) == .string("srv-1"))
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"jsonrpc":"2.0","id":7,"\u006dethod":"ping"}"#.utf8)) == .number(7))
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"jsonrpc":"1.0","id":"srv-1","method":"ping"}"#.utf8)) == nil)
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"id":"srv-1","method":"ping"}"#.utf8)) == nil)
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"id":7,"\u006dethod":"ping"}"#.utf8)) == nil)
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"jsonrpc":"2.0","method":"notifications/test"}"#.utf8)) == nil)
        #expect(
            HTTPClientTransport.incomingRequestID(
                in: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)) == nil)
    }

    @Test("HTTP 200 JSON-RPC error, unexpected content-type, or oversized body on initialize does not enter awaitingInitialized, adopt sessionID, or kill an open standalone GET")
    func failedInitialize2xxPayloadsPreserveHandshakeAndOpenStream() async throws {
        // Case 1: Initial POST initialize fails with HTTP 200 + JSON-RPC error + stray Mcp-Session-Id.
        do {
            let key = UUID().uuidString
            let getSessions = Locked<[String?]>([])
            let initAttempt = Locked(0)
            let initPayload = try Self.response(2, result: Self.initializeResult)
            let errorPayload = Data(
                #"{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Unsupported protocol version"}}"#.utf8)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getSessions.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                    return Self.reply(request, status: 405)
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let n = initAttempt.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if n == 1 {
                        return Self.reply(
                            request, status: 200, data: errorPayload,
                            headers: [HTTPHeaderName.sessionID: "rejected-init-sess"])
                    }
                    return Self.reply(
                        request, status: 200, data: initPayload,
                        headers: [HTTPHeaderName.sessionID: "accepted-init-sess"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25)
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                // Error payload must still be delivered to the caller, while sessionID and GET stay untouched.
                let stream = await transport.receive()
                var iterator = stream.makeAsyncIterator()
                let firstReceived = try await iterator.next()
                #expect(firstReceived == errorPayload)
                #expect(await transport.sessionID == nil)
                #expect(getSessions.withLock { $0.isEmpty })

                // A subsequent valid initialize + notifications/initialized succeeds and opens GET.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.sessionID == "accepted-init-sess")
                #expect(getSessions.withLock { $0.isEmpty })
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getSessions.withLock { $0 == ["accepted-init-sess"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 2: Active session with an open standalone GET receives rejected/malformed/oversized 2xx initialize replies.
        do {
            let key = UUID().uuidString
            defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

            let getSessions = Locked<[String?]>([])
            let firstStreamStopped = Locked(false)
            let initAttempt = Locked(0)
            let initPayload = try Self.response(1, result: Self.initializeResult)
            let reinitErrorPayload = Data(
                #"{"jsonrpc":"2.0","id":2,"error":{"code":-32600,"message":"Already initialized"}}"#.utf8)
            let oversizedPayload =
                Data(
                    #"{"jsonrpc":"2.0","id":4,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":""#
                        .utf8)
                + Data(repeating: UInt8(ascii: "x"), count: 1024)
                + Data(#"","version":"1"}}}"#.utf8)

            KeyedStreamingURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.contentType: "text/event-stream"])!
                    if count == 1 {
                        return .holdOpen(response, Data("id: ev-1\ndata: \n\n".utf8)) {
                            firstStreamStopped.withLock { $0 = true }
                        }
                    }
                    return .complete(response, Data())
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let n = initAttempt.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    switch n {
                    case 1:
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "application/json",
                                HTTPHeaderName.sessionID: "active-sess-1",
                            ])!
                        return .complete(response, initPayload)
                    case 2:
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "application/json",
                                HTTPHeaderName.sessionID: "stray-error-sess",
                            ])!
                        return .complete(response, reinitErrorPayload)
                    case 3:
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "text/plain",
                                HTTPHeaderName.sessionID: "stray-plain-sess",
                            ])!
                        return .complete(response, Data("not json".utf8))
                    default:
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "application/json",
                                HTTPHeaderName.sessionID: "stray-oversized-sess",
                            ])!
                        return .complete(response, oversizedPayload)
                    }
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: streamingConfiguration(key: key),
                maximumMessageLength: 512,
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.failed-reinit-open-stream") { _ in log })
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually {
                    getSessions.withLock { $0 == ["active-sess-1"] }
                        && log.messages.contains { $0.contains("Stored event ID for resumability") }
                })
                let generationBefore = await transport.standaloneStreamGeneration

                // Re-initialize rejected with 200 JSON-RPC error.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })
                #expect(await transport.sessionID == "active-sess-1")

                // Re-initialize answered with 200 text/plain.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })
                #expect(await transport.sessionID == "active-sess-1")

                // Re-initialize answered with oversized 200 JSON body.
                await #expect {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":4,"method":"initialize","params":{}}"#.utf8))
                } throws: { error in
                    if case .internalError(let detail?) = error as? MCPError {
                        return detail.contains("JSON response body longer than 512 bytes")
                    }
                    return false
                }
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })
                #expect(await transport.sessionID == "active-sess-1")
                #expect(getSessions.withLock { $0 == ["active-sess-1"] })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 3: Non-2xx (400 / 500) initialize replies carrying stray Mcp-Session-Id headers are ignored.
        for status in [400, 500] {
            let key = UUID().uuidString
            let gets = Mutex(0)
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    gets.withLock { $0 += 1 }
                    return Self.reply(request, status: 405)
                }
                return Self.reply(
                    request, status: status, data: Data("error".utf8),
                    headers: [
                        HTTPHeaderName.contentType: "text/plain",
                        HTTPHeaderName.sessionID: "stray-\(status)-sess",
                    ])
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.init-non2xx-\(status)") { _ in log })
            try await withCleanup {
                try await transport.connect()
                #expect(await eventually { log.messages.contains { $0.contains("Waiting for session initialization") } })
                await #expect {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                } throws: { error in
                    guard case .transportError(let httpError as HTTPStatusError) = error as? MCPError else {
                        return false
                    }
                    return httpError.statusCode == status
                }
                #expect(await transport.sessionID == nil)
                #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(gets.withLock { $0 == 0 })
            } cleanup: {
                await transport.disconnect()
            }
        }
    }

    @Test("SSE initialize replies only enter awaitingInitialized and adopt sessionID on a matching JSON-RPC result, including across SEP-1699 resumption")
    func sseInitializeRepliesCheckPayloadAndResumption() async throws {
        // Case 1: Direct non-resumed SSE initialize carrying a JSON-RPC error does not adopt sessionID or open GET.
        do {
            let key = UUID().uuidString
            let gets = Locked(0)
            let sseError = Data(
                "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad init\"}}\n\n".utf8)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    gets.withLock { $0 += 1 }
                    return Self.reply(request, status: 405)
                }
                return Self.reply(
                    request, status: 200, data: sseError,
                    headers: [
                        HTTPHeaderName.contentType: "text/event-stream",
                        HTTPHeaderName.sessionID: "sse-error-sess",
                    ])
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.sse-init-error") { _ in log })
            try await withCleanup {
                try await transport.connect()
                #expect(await eventually { log.messages.contains { $0.contains("Waiting for session initialization") } })
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                let stream = await transport.receive()
                var iterator = stream.makeAsyncIterator()
                let received = try await iterator.next()
                #expect(received != nil)
                #expect(await transport.sessionID == nil)
                #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(gets.withLock { $0 == 0 })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 2: Direct non-resumed SSE initialize carrying a valid result adopts sessionID,
        // holds standalone GET until notifications/initialized, and then opens GET.
        do {
            let key = UUID().uuidString
            let initPayload = String(decoding: try Self.response(1, result: Self.initializeResult), as: UTF8.self)
            let standaloneGets = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    standaloneGets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                    return Self.reply(request, status: 405)
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    return Self.reply(
                        request, status: 200,
                        data: Data("data: \(initPayload)\n\n".utf8),
                        headers: [
                            HTTPHeaderName.contentType: "text/event-stream",
                            HTTPHeaderName.sessionID: "sse-direct-sess",
                        ])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25)
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.sessionID == "sse-direct-sess")
                #expect(standaloneGets.withLock { $0.isEmpty })

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { standaloneGets.withLock { $0 == ["sse-direct-sess"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 3: SSE initialize primed then resumed via SEP-1699 carries pending sessionID on resumption GET,
        // adopts sessionID on the resumed result, holds standalone GET until notifications/initialized, and then opens GET.
        do {
            let key = UUID().uuidString
            let initPayload = String(decoding: try Self.response(1, result: Self.initializeResult), as: UTF8.self)
            let resumeRequests = Locked<[(sessionID: String?, lastEventID: String?)]>([])
            let standaloneGets = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    if let lastEventID = request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID) {
                        resumeRequests.withLock {
                            $0.append((request.value(forHTTPHeaderField: HTTPHeaderName.sessionID), lastEventID))
                        }
                        return Self.reply(
                            request, status: 200,
                            data: Data("id: p2\ndata: \(initPayload)\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    standaloneGets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                    return Self.reply(request, status: 405)
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    return Self.reply(
                        request, status: 200,
                        data: Data("id: p1\nretry: 10\ndata: \n\n".utf8),
                        headers: [
                            HTTPHeaderName.contentType: "text/event-stream",
                            HTTPHeaderName.sessionID: "sse-resumed-sess",
                        ])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25)
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                let resumes = resumeRequests.withLock { $0 }
                #expect(resumes.count == 1)
                #expect(resumes.first?.sessionID == "sse-resumed-sess")
                #expect(resumes.first?.lastEventID == "p1")
                #expect(await transport.sessionID == "sse-resumed-sess")
                // Standalone GET must still be parked until notifications/initialized completes.
                #expect(standaloneGets.withLock { $0.isEmpty })

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { standaloneGets.withLock { $0 == ["sse-resumed-sess"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 4: Primed SSE initialize whose SEP-1699 resumed GET returns a JSON-RPC error discards
        // pending sessionID and opens no standalone GET.
        do {
            let key = UUID().uuidString
            let resumeCount = Locked(0)
            let standaloneGets = Locked(0)
            let sseError = Data(
                "id: p2\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"resumed err\"}}\n\n"
                    .utf8)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    if request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID) != nil {
                        resumeCount.withLock { $0 += 1 }
                        return Self.reply(
                            request, status: 200, data: sseError,
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    standaloneGets.withLock { $0 += 1 }
                    return Self.reply(request, status: 405)
                }
                return Self.reply(
                    request, status: 200,
                    data: Data("id: p1\nretry: 10\ndata: \n\n".utf8),
                    headers: [
                        HTTPHeaderName.contentType: "text/event-stream",
                        HTTPHeaderName.sessionID: "sse-resumed-err-sess",
                    ])
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25,
                logger: Logger(label: "mcp.test.sse-resumed-err") { _ in log })
            try await withCleanup {
                try await transport.connect()
                #expect(await eventually { log.messages.contains { $0.contains("Waiting for session initialization") } })
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                let stream = await transport.receive()
                var iterator = stream.makeAsyncIterator()
                let received = try await iterator.next()
                #expect(received != nil)
                #expect(resumeCount.withLock { $0 == 1 })
                #expect(await transport.sessionID == nil)
                #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(standaloneGets.withLock { $0 == 0 })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 5: Primed SSE initialize where initial POST omits Mcp-Session-Id and the same-origin
        // resumed GET supplies Mcp-Session-Id adopts it on the matching result and holds standalone GET.
        do {
            let key = UUID().uuidString
            let initPayload = String(decoding: try Self.response(1, result: Self.initializeResult), as: UTF8.self)
            let standaloneGets = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    if request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID) != nil {
                        return Self.reply(
                            request, status: 200,
                            data: Data("id: p2\ndata: \(initPayload)\n\n".utf8),
                            headers: [
                                HTTPHeaderName.contentType: "text/event-stream",
                                HTTPHeaderName.sessionID: "sse-resume-header-sess",
                            ])
                    }
                    standaloneGets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                    return Self.reply(request, status: 405)
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    return Self.reply(
                        request, status: 200,
                        data: Data("id: p1\nretry: 10\ndata: \n\n".utf8),
                        headers: [HTTPHeaderName.contentType: "text/event-stream"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25)
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                #expect(await transport.sessionID == "sse-resume-header-sess")
                #expect(standaloneGets.withLock { $0.isEmpty })

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { standaloneGets.withLock { $0 == ["sse-resume-header-sess"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }

        // Case 6: Multi-hop SEP-1699 initialize resumption where POST initialize omits Mcp-Session-Id,
        // resumption GET #1 supplies Mcp-Session-Id and closes after an intermediate event, and resumption
        // GET #2 carries that latched session ID and omits the header on the final InitializeResult reply.
        do {
            let key = UUID().uuidString
            let initPayload = String(decoding: try Self.response(1, result: Self.initializeResult), as: UTF8.self)
            let resumeRequests = Locked<[(sessionID: String?, lastEventID: String?)]>([])
            let standaloneGets = Locked<[String?]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    if let lastEventID = request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID) {
                        let hop = resumeRequests.withLock { list -> Int in
                            list.append((request.value(forHTTPHeaderField: HTTPHeaderName.sessionID), lastEventID))
                            return list.count
                        }
                        if hop == 1 {
                            return Self.reply(
                                request, status: 200,
                                data: Data(
                                    "id: p2\nretry: 10\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"t\",\"progress\":1}}\n\n"
                                        .utf8),
                                headers: [
                                    HTTPHeaderName.contentType: "text/event-stream",
                                    HTTPHeaderName.sessionID: "sse-hop1-sess",
                                ])
                        }
                        return Self.reply(
                            request, status: 200,
                            data: Data("id: p3\ndata: \(initPayload)\n\n".utf8),
                            headers: [HTTPHeaderName.contentType: "text/event-stream"])
                    }
                    standaloneGets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                    return Self.reply(request, status: 405)
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    return Self.reply(
                        request, status: 200,
                        data: Data("id: p1\nretry: 10\ndata: \n\n".utf8),
                        headers: [HTTPHeaderName.contentType: "text/event-stream"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25)
            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                let resumes = resumeRequests.withLock { $0 }
                #expect(resumes.count == 2)
                #expect(resumes[0].sessionID == nil)
                #expect(resumes[0].lastEventID == "p1")
                #expect(resumes[1].sessionID == "sse-hop1-sess")
                #expect(resumes[1].lastEventID == "p2")
                #expect(await transport.sessionID == "sse-hop1-sess")
                #expect(standaloneGets.withLock { $0.isEmpty })

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { standaloneGets.withLock { $0 == ["sse-hop1-sess"] } })
            } cleanup: {
                await transport.disconnect()
            }
        }
    }

    @Test("Mid-initialize SSE server requests carry pending Mcp-Session-Id on client reply POSTs without prematurely opening standalone GET")
    func midInitializeSSEServerRequestsCarryPendingSessionID() async throws {
        // Case 1: Initial handshake where POST initialize SSE stream sends a server ping before InitializeResult.
        do {
            let key = UUID().uuidString
            defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

            let initPayload = String(decoding: try Self.response(1, result: Self.initializeResult), as: UTF8.self)
            let pingReplySessionIDs = Locked<[String?]>([])
            let standaloneGets = Locked<[String?]>([])
            let (pingRepliedStream, pingRepliedContinuation) = AsyncStream<Void>.makeStream()

            KeyedStreamingURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    standaloneGets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return .complete(response, Data())
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            HTTPHeaderName.contentType: "text/event-stream",
                            HTTPHeaderName.sessionID: "mid-init-s1",
                        ])!
                    return .stream(response) { emit, finish in
                        emit(Data("data: {\"jsonrpc\":\"2.0\",\"id\":\"srv-ping-1\",\"method\":\"ping\"}\n\n".utf8))
                        for await _ in pingRepliedStream {
                            break
                        }
                        guard !Task.isCancelled else { return }
                        emit(Data("data: \(initPayload)\n\n".utf8))
                        finish()
                    }
                }
                if bodyText.contains("\"srv-ping-1\"") {
                    pingReplySessionIDs.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    // Echo Mcp-Session-Id on the 202 reply to ensure it does not prematurely commit sessionID or open GET.
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.sessionID: "mid-init-s1"])!
                    return .complete(response, Data())
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: streamingConfiguration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                protocolVersion: Version.v2025_11_25)
            try await withCleanup {
                try await transport.connect()
                let receiveStream = await transport.receive()
                let initTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                }
                var iterator = receiveStream.makeAsyncIterator()
                let pingData = try #require(try await iterator.next())
                #expect(String(decoding: pingData, as: UTF8.self).contains("srv-ping-1"))
                // Before InitializeResult arrives, sessionID is still uncommitted and no GET has opened.
                #expect(await transport.sessionID == nil)
                #expect(standaloneGets.withLock { $0.isEmpty })

                // Client answers the server ping; reply POST must carry the pending initialize session ID,
                // and its echoed Mcp-Session-Id 202 must not commit sessionID or open GET before InitializeResult.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"srv-ping-1","result":{}}"#.utf8))
                #expect(pingReplySessionIDs.withLock { $0 == ["mid-init-s1"] })
                #expect(await transport.sessionID == nil)
                #expect(standaloneGets.withLock { $0.isEmpty })

                // Unblock InitializeResult only after the 202 ping reply has been fully processed.
                pingRepliedContinuation.yield()
                pingRepliedContinuation.finish()

                let initReply = try #require(try await iterator.next())
                #expect(String(decoding: initReply, as: UTF8.self).contains("protocolVersion"))
                try await initTask.value
                #expect(await transport.sessionID == "mid-init-s1")
                #expect(standaloneGets.withLock { $0.isEmpty })

                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { standaloneGets.withLock { $0 == ["mid-init-s1"] } })
            } cleanup: {
                pingRepliedContinuation.finish()
                await transport.disconnect()
            }
        }

        // Case 2: Re-initialization from an active session sends the new pending session ID on mid-initialize
        // ping replies, ignores echoed Mcp-Session-Id on the 202 reply, and preserves the active session &
        // open standalone GET if re-initialize returns an error.
        do {
            let key = UUID().uuidString
            defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

            let initPayload = try Self.response(1, result: Self.initializeResult)
            let pingReplySessionIDs = Locked<[String?]>([])
            let getSessions = Locked<[String?]>([])
            let firstStreamStopped = Locked(false)
            let initAttempt = Locked(0)
            let (pingRepliedStream, pingRepliedContinuation) = AsyncStream<Void>.makeStream()

            KeyedStreamingURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.contentType: "text/event-stream"])!
                    if count == 1 {
                        return .holdOpen(response, Data("id: ev-1\ndata: \n\n".utf8)) {
                            firstStreamStopped.withLock { $0 = true }
                        }
                    }
                    return .complete(response, Data())
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let n = initAttempt.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if n == 1 {
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "application/json",
                                HTTPHeaderName.sessionID: "active-s1",
                            ])!
                        return .complete(response, initPayload)
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            HTTPHeaderName.contentType: "text/event-stream",
                            HTTPHeaderName.sessionID: "reinit-s2",
                        ])!
                    return .stream(response) { emit, finish in
                        emit(Data("data: {\"jsonrpc\":\"2.0\",\"id\":\"srv-ping-2\",\"method\":\"ping\"}\n\n".utf8))
                        for await _ in pingRepliedStream {
                            break
                        }
                        guard !Task.isCancelled else { return }
                        emit(
                            Data(
                                "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32600,\"message\":\"rejected\"}}\n\n"
                                    .utf8))
                        finish()
                    }
                }
                if bodyText.contains("\"srv-ping-2\"") {
                    pingReplySessionIDs.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    // Echo Mcp-Session-Id on the 202 reply to ensure it cannot overwrite active-s1.
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.sessionID: "reinit-s2"])!
                    return .complete(response, Data())
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: streamingConfiguration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                logger: Logger(label: "mcp.test.reinit-mid-ping") { _ in log })
            try await withCleanup {
                try await transport.connect()
                let receiveStream = await transport.receive()
                var iterator = receiveStream.makeAsyncIterator()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                _ = try await iterator.next()
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually {
                    getSessions.withLock { $0 == ["active-s1"] }
                        && log.messages.contains { $0.contains("Stored event ID for resumability") }
                })
                let generationBefore = await transport.standaloneStreamGeneration

                let reinitTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                }
                let pingData = try #require(try await iterator.next())
                #expect(String(decoding: pingData, as: UTF8.self).contains("srv-ping-2"))

                // Reply POST must carry the pending re-initialize session ID ("reinit-s2"), not "active-s1",
                // and its echoed Mcp-Session-Id 202 must not overwrite active-s1.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"srv-ping-2","result":{}}"#.utf8))
                #expect(pingReplySessionIDs.withLock { $0 == ["reinit-s2"] })
                #expect(await transport.sessionID == "active-s1")
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })

                // Unblock re-initialize error only after the 202 ping reply has been fully processed.
                pingRepliedContinuation.yield()
                pingRepliedContinuation.finish()

                let errorReply = try #require(try await iterator.next())
                #expect(String(decoding: errorReply, as: UTF8.self).contains("rejected"))
                try await reinitTask.value

                // Because re-initialize returned a JSON-RPC error, active-s1 and its open GET stream remain intact.
                #expect(await transport.sessionID == "active-s1")
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })
                #expect(getSessions.withLock { $0 == ["active-s1"] })
            } cleanup: {
                pingRepliedContinuation.finish()
                await transport.disconnect()
            }
        }

        // Case 3: Suspended reply POSTs keep the pending-initialize binding captured at send() time across
        // requestModifier suspension — both when a mid-initialize reply outlives a failed initialize stream
        // and when a normal reply shares a numeric ID with a concurrent re-initialize server request.
        do {
            // Subcase 3a: mid-initialize reply suspended in requestModifier while initialize fails & clears map.
            let key = UUID().uuidString
            defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

            let initPayload = try Self.response(1, result: Self.initializeResult)
            let pingReplySessionIDs = Locked<[String?]>([])
            let getSessions = Locked<[String?]>([])
            let firstStreamStopped = Locked(false)
            let initAttempt = Locked(0)
            let (finishInitStream, finishInitContinuation) = AsyncStream<Void>.makeStream()
            let (modifierEnteredStream, modifierEnteredContinuation) = AsyncStream<Void>.makeStream()
            let (releaseModifierStream, releaseModifierContinuation) = AsyncStream<Void>.makeStream()

            KeyedStreamingURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.contentType: "text/event-stream"])!
                    if count == 1 {
                        return .holdOpen(response, Data("id: ev-1\ndata: \n\n".utf8)) {
                            firstStreamStopped.withLock { $0 = true }
                        }
                    }
                    return .complete(response, Data())
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let n = initAttempt.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if n == 1 {
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "application/json",
                                HTTPHeaderName.sessionID: "active-s1",
                            ])!
                        return .complete(response, initPayload)
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            HTTPHeaderName.contentType: "text/event-stream",
                            HTTPHeaderName.sessionID: "reinit-s2",
                        ])!
                    return .stream(response) { emit, finish in
                        emit(Data("data: {\"jsonrpc\":\"2.0\",\"id\":\"srv-ping-3\",\"method\":\"ping\"}\n\n".utf8))
                        for await _ in finishInitStream {
                            break
                        }
                        guard !Task.isCancelled else { return }
                        emit(
                            Data(
                                "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32600,\"message\":\"rejected\"}}\n\n"
                                    .utf8))
                        finish()
                    }
                }
                if bodyText.contains("\"srv-ping-3\"") {
                    pingReplySessionIDs.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.sessionID: "reinit-s2"])!
                    return .complete(response, Data())
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: streamingConfiguration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                requestModifier: { request in
                    if let body = request.httpBody, String(decoding: body, as: UTF8.self).contains("\"srv-ping-3\"") {
                        modifierEnteredContinuation.yield()
                        modifierEnteredContinuation.finish()
                        for await _ in releaseModifierStream {
                            break
                        }
                    }
                },
                logger: Logger(label: "mcp.test.reinit-suspended-ping") { _ in log })
            try await withCleanup {
                try await transport.connect()
                let receiveStream = await transport.receive()
                var iterator = receiveStream.makeAsyncIterator()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                _ = try await iterator.next()
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually {
                    getSessions.withLock { $0 == ["active-s1"] }
                        && log.messages.contains { $0.contains("Stored event ID for resumability") }
                })
                let generationBefore = await transport.standaloneStreamGeneration

                let reinitTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                }
                let pingData = try #require(try await iterator.next())
                #expect(String(decoding: pingData, as: UTF8.self).contains("srv-ping-3"))

                let pingReplyTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"srv-ping-3","result":{}}"#.utf8))
                }
                for await _ in modifierEnteredStream {
                    break
                }

                // Finish POST initialize with an error while pingReplyTask is still suspended in requestModifier.
                finishInitContinuation.yield()
                finishInitContinuation.finish()
                let errorReply = try #require(try await iterator.next())
                #expect(String(decoding: errorReply, as: UTF8.self).contains("rejected"))
                try await reinitTask.value

                // Resume pingReplyTask: it must still use its captured "reinit-s2" binding (not "active-s1"),
                // and the echoed "reinit-s2" header on its 202 must not overwrite "active-s1".
                releaseModifierContinuation.yield()
                releaseModifierContinuation.finish()
                try await pingReplyTask.value

                #expect(pingReplySessionIDs.withLock { $0 == ["reinit-s2"] })
                #expect(await transport.sessionID == "active-s1")
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })
            } cleanup: {
                finishInitContinuation.finish()
                modifierEnteredContinuation.finish()
                releaseModifierContinuation.finish()
                await transport.disconnect()
            }
        }

        do {
            // Subcase 3b: normal reply (id: 1) suspended in requestModifier while concurrent re-initialize
            // emits a server request with the same id: 1 must still send active-s1, not reinit-s2.
            let key = UUID().uuidString
            defer { KeyedStreamingURLProtocol.clearHandler(key: key) }

            let initPayload = try Self.response(1, result: Self.initializeResult)
            let normalReplySessionIDs = Locked<[String?]>([])
            let getSessions = Locked<[String?]>([])
            let firstStreamStopped = Locked(false)
            let initAttempt = Locked(0)
            let (finishInitStream, finishInitContinuation) = AsyncStream<Void>.makeStream()
            let (modifierEnteredStream, modifierEnteredContinuation) = AsyncStream<Void>.makeStream()
            let (releaseModifierStream, releaseModifierContinuation) = AsyncStream<Void>.makeStream()

            KeyedStreamingURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let count = getSessions.withLock { sessions -> Int in
                        sessions.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                        return sessions.count
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [HTTPHeaderName.contentType: "text/event-stream"])!
                    if count == 1 {
                        return .holdOpen(response, Data("id: ev-1\ndata: \n\n".utf8)) {
                            firstStreamStopped.withLock { $0 = true }
                        }
                    }
                    return .complete(response, Data())
                }
                let bodyText = String(decoding: Self.body(of: request), as: UTF8.self)
                if bodyText.contains("\"initialize\"") {
                    let n = initAttempt.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if n == 1 {
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                HTTPHeaderName.contentType: "application/json",
                                HTTPHeaderName.sessionID: "active-s1",
                            ])!
                        return .complete(response, initPayload)
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            HTTPHeaderName.contentType: "text/event-stream",
                            HTTPHeaderName.sessionID: "reinit-s2",
                        ])!
                    return .stream(response) { emit, finish in
                        emit(Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n\n".utf8))
                        for await _ in finishInitStream {
                            break
                        }
                        guard !Task.isCancelled else { return }
                        emit(
                            Data(
                                "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32600,\"message\":\"rejected\"}}\n\n"
                                    .utf8))
                        finish()
                    }
                }
                if bodyText.contains("\"normalReply\"") {
                    normalReplySessionIDs.withLock {
                        $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    }
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return .complete(response, Data())
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .complete(response, Data())
            }

            let log = CapturingLogHandler(minimumLevel: .debug)
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: streamingConfiguration(key: key),
                sessionIDWaitTimeout: .seconds(60),
                requestModifier: { request in
                    if let body = request.httpBody, String(decoding: body, as: UTF8.self).contains("\"normalReply\"") {
                        modifierEnteredContinuation.yield()
                        modifierEnteredContinuation.finish()
                        for await _ in releaseModifierStream {
                            break
                        }
                    }
                },
                logger: Logger(label: "mcp.test.normal-reply-id-collision") { _ in log })
            try await withCleanup {
                try await transport.connect()
                let receiveStream = await transport.receive()
                var iterator = receiveStream.makeAsyncIterator()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                _ = try await iterator.next()
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually {
                    getSessions.withLock { $0 == ["active-s1"] }
                        && log.messages.contains { $0.contains("Stored event ID for resumability") }
                })
                let generationBefore = await transport.standaloneStreamGeneration

                // Normal reply (id: 1) starts and suspends in requestModifier while pendingInitializeServerRequests is empty.
                let normalReplyTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{"normalReply":true}}"#.utf8))
                }
                for await _ in modifierEnteredStream {
                    break
                }

                // Concurrent re-initialize SSE emits a server request with the colliding id: 1.
                let reinitTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#.utf8))
                }
                let collidingPing = try #require(try await iterator.next())
                #expect(String(decoding: collidingPing, as: UTF8.self).contains("\"ping\""))

                // Resume normalReplyTask: it must still use active-s1, not reinit-s2.
                releaseModifierContinuation.yield()
                releaseModifierContinuation.finish()
                try await normalReplyTask.value
                #expect(normalReplySessionIDs.withLock { $0 == ["active-s1"] })

                finishInitContinuation.yield()
                finishInitContinuation.finish()
                let errorReply = try #require(try await iterator.next())
                #expect(String(decoding: errorReply, as: UTF8.self).contains("rejected"))
                try await reinitTask.value

                #expect(await transport.sessionID == "active-s1")
                #expect(await transport.standaloneStreamGeneration == generationBefore)
                #expect(!firstStreamStopped.withLock { $0 })
            } cleanup: {
                finishInitContinuation.finish()
                modifierEnteredContinuation.finish()
                releaseModifierContinuation.finish()
                await transport.disconnect()
            }
        }
    }

    @Test("Client.connect waits for initial standalone GET dispatch after notifications/initialized without blocking on headers")
    func connectWaitsForInitialStandaloneGETDispatchAfterInitialized() async throws {
        // Case 1: Gated GET requestModifier + authorizer — connect() waits until both requestModifier
        // and authorizer.authorizationHeaders complete and GET is dispatched on URLSession, then
        // listTools() runs strictly after.
        do {
            actor Flag {
                var value = false
                func set() { value = true }
            }
            final class RecordingAuthorizer: HTTPClientAuthorizer {
                let onGETAuth: @Sendable () -> Void
                var maximumAuthorizationAttempts: Int { 1 }
                init(onGETAuth: @escaping @Sendable () -> Void) { self.onGETAuth = onGETAuth }
                func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
                    if method == "GET" {
                        onGETAuth()
                    }
                    return ["Authorization": "Bearer test-token"]
                }
                func handleChallenge(
                    _ challenge: HTTPAuthorizationChallenge, session: URLSession
                ) async throws -> HTTPChallengeResult { .unhandled }
            }

            let key = UUID().uuidString
            let getGate = AuthorizerGate()
            let getModifierEntered = Locked(false)
            let getReceived = Locked(false)
            let connectFinished = Flag()
            let events = Locked<[String]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getReceived.withLock { $0 = true }
                    return Self.reply(
                        request,
                        status: 200,
                        data: Data("retry: 60000\n\n".utf8),
                        headers: [HTTPHeaderName.contentType: "text/event-stream"])
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    events.withLock { $0.append("POST initialize") }
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "ordered-session"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    events.withLock { $0.append("POST notifications/initialized") }
                    return Self.reply(request, status: 202)
                }
                if object["method"] == .string(ListTools.name) {
                    events.withLock { $0.append("POST tools/list") }
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: .object(["tools": .array([])])))
                }
                return Self.reply(request, status: 202)
            }

            let authorizer = RecordingAuthorizer {
                events.withLock { $0.append("GET authorized") }
            }
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(3600),
                authorizer: authorizer
            ) { request in
                if request.httpMethod == "GET" {
                    getModifierEntered.withLock { $0 = true }
                    await getGate.wait()
                    events.withLock { $0.append("GET modifier finished") }
                }
            }
            let client = Client(info: .init(name: "ordered", version: "1"), configuration: .handshake)

            try await withCleanup {
                let connectTask = Task {
                    _ = try await client.connect(transport: transport)
                    await connectFinished.set()
                }
                #expect(await eventually { getModifierEntered.withLock { $0 } })
                // Both handshake POSTs completed before GET entered requestModifier, and connect()
                // stays suspended until GET finishes modification, authorization, and dispatch.
                #expect(events.withLock { $0 } == ["POST initialize", "POST notifications/initialized"])
                #expect(await !connectFinished.value)

                await getGate.open()
                try await connectTask.value
                #expect(await connectFinished.value)
                #expect(
                    events.withLock { $0 } == [
                        "POST initialize",
                        "POST notifications/initialized",
                        "GET modifier finished",
                        "GET authorized",
                    ])

                _ = try await client.listTools()
                #expect(await eventually { getReceived.withLock { $0 } })
            } cleanup: {
                await getGate.open()
                await client.disconnect()
            }

            #expect(
                events.withLock { $0 } == [
                    "POST initialize",
                    "POST notifications/initialized",
                    "GET modifier finished",
                    "GET authorized",
                    "POST tools/list",
                ])
        }

        // Case 2: Unprimed SSE stream whose response headers do not arrive immediately (matching
        // Darwin CFNetwork buffering didReceive response: until the first body byte on 0-byte
        // text/event-stream responses) — connect() returns promptly once GET is dispatched instead
        // of stalling for sessionIDWaitTimeout.
        do {
            let key = UUID().uuidString
            let headersGate = AuthorizerGate()
            let getArrived = Locked(false)
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    getArrived.withLock { $0 = true }
                    await headersGate.wait()
                    return Self.reply(
                        request,
                        status: 200,
                        data: Data("retry: 60000\n\n".utf8),
                        headers: [HTTPHeaderName.contentType: "text/event-stream"])
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "unprimed-sse-session"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(3600),
                logger: Logger(label: "mcp.test.unprimed-sse") { _ in log })
            let client = Client(info: .init(name: "unprimed-sse", version: "1"), configuration: .handshake)

            try await withCleanup {
                _ = try await client.connect(transport: transport)
                #expect(await eventually { getArrived.withLock { $0 } })
            } cleanup: {
                await headersGate.open()
                await client.disconnect()
            }

            #expect(!log.messages.contains { $0.contains("Timeout waiting for initial standalone GET dispatch") })
        }
    }

    @Test(
        "Client.connect settles promptly without failing when initial standalone GET gets 405, network error, or modifier error",
        arguments: [405, -1, -2])
    func connectDoesNotFailWhenInitialStandaloneGETFails(getOutcome: Int) async throws {
        let key = UUID().uuidString
        let getAttempted = Mutex(false)
        let log = CapturingLogHandler(minimumLevel: .debug)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                getAttempted.withLock { $0 = true }
                if getOutcome == -1 {
                    throw URLError(.cannotConnectToHost)
                }
                return Self.reply(request, status: getOutcome)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "fail-get-session"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            opensStandaloneStream: true,
            sessionIDWaitTimeout: .seconds(3600),
            requestModifier: { request in
                if request.httpMethod == "GET", getOutcome == -2 {
                    getAttempted.withLock { $0 = true }
                    throw URLError(.userAuthenticationRequired)
                }
            },
            logger: Logger(label: "mcp.test.fail-get-\(getOutcome)") { _ in log })
        let client = Client(info: .init(name: "fail-get", version: "1"), configuration: .handshake)

        try await withCleanup {
            _ = try await client.connect(transport: transport)
            #expect(await eventually { getAttempted.withLock { $0 } })
        } cleanup: {
            await client.disconnect()
        }

        #expect(!log.messages.contains { $0.contains("Timeout waiting for initial standalone GET dispatch") })
    }

    @Test("Client.connect proceeds on sessionIDWaitTimeout and cancels promptly if initial standalone GET dispatch stalls")
    func connectBoundsAndCancelsStalledInitialStandaloneGET() async throws {
        // Case 1: Initial GET stalled in requestModifier times out deterministically on sleeper
        // expiration without failing connect().
        do {
            let key = UUID().uuidString
            let getGate = AuthorizerGate()
            let getEntered = Locked(false)
            let initializedReplied = Locked(false)
            let dispatchSleepEntered = Locked(false)
            let dispatchSleepGate = HTTPClientTransport.SessionIDSignal()
            let log = CapturingLogHandler(minimumLevel: .debug)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "stall-timeout-session"])
                }
                if object["method"] == .string(InitializedNotification.name) {
                    initializedReplied.withLock { $0 = true }
                }
                return Self.reply(request, status: 202)
            }

            let sleeper = AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { _ in },
                sleepFor: { _ in
                    // Once notifications/initialized has received 202, the only sleep is
                    // standaloneStreamDispatchWait.wait(...). Gate it deterministically so it cannot
                    // fire before GET enters requestModifier regardless of task scheduling order.
                    if initializedReplied.withLock({ $0 }) {
                        dispatchSleepEntered.withLock { $0 = true }
                        if await dispatchSleepGate.wait(timeout: nil) == .cancelled {
                            throw CancellationError()
                        }
                        return
                    }
                    // Hold pre-ready waits open until cancelled by notifications/initialized.
                    if await HTTPClientTransport.SessionIDSignal().wait(timeout: nil) == .cancelled {
                        throw CancellationError()
                    }
                },
                wallClock: { Date() },
                randomUnit: { 0.5 })

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(60),
                requestModifier: { request in
                    if request.httpMethod == "GET" {
                        getEntered.withLock { $0 = true }
                        await getGate.wait()
                    }
                },
                logger: Logger(label: "mcp.test.stall-timeout") { _ in log })
            await transport.setSleeper(sleeper)
            let client = Client(info: .init(name: "stall-timeout", version: "1"), configuration: .handshake)

            try await withCleanup {
                let connectTask = Task {
                    try await client.connect(transport: transport)
                }
                #expect(await eventually { getEntered.withLock { $0 } })
                #expect(await eventually { dispatchSleepEntered.withLock { $0 } })
                dispatchSleepGate.signal()
                _ = try await connectTask.value
                #expect(getEntered.withLock { $0 })
            } cleanup: {
                dispatchSleepGate.signal()
                await getGate.open()
                await client.disconnect()
            }

            #expect(log.messages.contains { $0.contains("Timeout waiting for initial standalone GET dispatch") })
        }

        // Case 2: Cancelling connect() while awaiting stalled GET dispatch exits promptly with CancellationError.
        do {
            let key = UUID().uuidString
            let getGate = AuthorizerGate()
            let getEntered = Locked(false)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "stall-cancel-session"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(60)
            ) { request in
                if request.httpMethod == "GET" {
                    getEntered.withLock { $0 = true }
                    await getGate.wait()
                }
            }
            let client = Client(info: .init(name: "stall-cancel", version: "1"), configuration: .handshake)

            try await withCleanup {
                let connectTask = Task {
                    try await client.connect(transport: transport)
                }
                #expect(await eventually { getEntered.withLock { $0 } })
                connectTask.cancel()
                await #expect(throws: CancellationError.self) {
                    _ = try await connectTask.value
                }
            } cleanup: {
                await getGate.open()
                await client.disconnect()
            }
        }
    }

    @Test("disconnect() during initial standalone GET dispatch wait fails notifications/initialized with connectionClosed")
    func disconnectDuringStandaloneGETDispatchWaitFailsSend() async throws {
        let key = UUID().uuidString
        let getGate = AuthorizerGate()
        let getEntered = Mutex(false)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "disconnect-wait-session"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            opensStandaloneStream: true,
            sessionIDWaitTimeout: .seconds(3600),
            protocolVersion: Version.v2025_11_25
        ) { request in
            if request.httpMethod == "GET" {
                getEntered.withLock { $0 = true }
                await getGate.wait()
            }
        }

        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            let sendTask = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            #expect(await eventually { getEntered.withLock { $0 } })
            await transport.disconnect()
            await #expect(throws: MCPError.connectionClosed) {
                try await sendTask.value
            }
        } cleanup: {
            await getGate.open()
            await transport.disconnect()
        }
    }

    @Test("Pre-initialization GET modifier error restarts backing-off stream on notifications/initialized")
    func preInitGETModifierErrorRestartsBackingOffStreamOnInitialized() async throws {
        let key = UUID().uuidString
        let modifierAttempts = Mutex(0)
        let backoffEntered = Mutex(false)
        let backoffGate = HTTPClientTransport.SessionIDSignal()
        let secondGETDispatched = Mutex(false)
        let gets = Mutex<[String?]>([])

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                gets.withLock { $0.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)) }
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "restart-backoff-session"])
            }
            return Self.reply(request, status: 202)
        }

        let sleeper = AsyncSleeper(
            now: { ContinuousClock.now },
            sleepUntil: { _ in },
            sleepFor: { _ in
                // Once the first GET failed in requestModifier, hold the reconnect backoff sleep open
                // until notifications/initialized cancels and replaces the stream task.
                if modifierAttempts.withLock({ $0 }) >= 1 {
                    backoffEntered.withLock { $0 = true }
                    if await backoffGate.wait(timeout: nil) == .cancelled {
                        throw CancellationError()
                    }
                }
                // Let the initial pre-init wait expire so GET attempt #1 fires before notifications/initialized.
            },
            wallClock: { Date() },
            randomUnit: { 0.5 })

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            opensStandaloneStream: true,
            sessionIDWaitTimeout: .seconds(60),
            protocolVersion: Version.v2025_11_25
        ) { request in
            guard request.httpMethod == "GET" else { return }
            let attempt = modifierAttempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw URLError(.userAuthenticationRequired)
            }
            secondGETDispatched.withLock { $0 = true }
        }
        await transport.setSleeper(sleeper)

        try await withCleanup {
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            // Wait until pre-init GET #1 failed in requestModifier and parked in reconnect backoff.
            #expect(await eventually { backoffEntered.withLock { $0 } })
            #expect(gets.withLock { $0.isEmpty })

            // notifications/initialized must replace the backing-off stream and wait for GET #2 dispatch.
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(secondGETDispatched.withLock { $0 })
            #expect(await eventually { gets.withLock { $0 } == ["restart-backoff-session"] })
        } cleanup: {
            backoffGate.signal()
            await transport.disconnect()
        }
    }

    @Test("Client.connectTimeout excludes standalone GET requestModifier and authorizer time after notifications/initialized")
    func connectTimeoutExcludesStandaloneGETAuthorizationTime() async throws {
        final class GatedGETAuthorizer: HTTPClientAuthorizer {
            let clock: TestClock
            let getAuthEntered = Mutex(false)
            let getAuthGate = AuthorizerGate()
            let initAuthRan = Mutex(false)
            var maximumAuthorizationAttempts: Int { 1 }

            init(clock: TestClock) {
                self.clock = clock
            }

            func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
                if method == "GET" {
                    getAuthEntered.withLock { $0 = true }
                    await getAuthGate.wait()
                } else if !initAuthRan.withLock({ let was = $0; $0 = true; return was }) {
                    // Simulate 3s of OAuth work during POST initialize so we also verify
                    // initialize's completed intervals are preserved when standalone GET appends its own.
                    clock.advance(by: .seconds(3))
                }
                return ["Authorization": "Bearer gated-token"]
            }

            func handleChallenge(
                _ challenge: HTTPAuthorizationChallenge, session: URLSession
            ) async throws -> HTTPChallengeResult { .unhandled }
        }

        let key = UUID().uuidString
        let clock = TestClock()
        let getModifierEntered = Mutex(false)
        let getModifierGate = AuthorizerGate()
        let authorizer = GatedGETAuthorizer(clock: clock)

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "connect-timeout-auth-session"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            opensStandaloneStream: true,
            sessionIDWaitTimeout: .seconds(30),
            authorizer: authorizer
        ) { request in
            if request.httpMethod == "GET" {
                getModifierEntered.withLock { $0 = true }
                await getModifierGate.wait()
            }
        }
        await transport.setClock { clock.now }
        await transport.setSleeper(clock.sleeper)

        var clientConfig = Client.Configuration.handshake
        clientConfig.connectTimeout = .seconds(5)
        let client = Client(info: .init(name: "connect-timeout-auth", version: "1"), configuration: clientConfig)
        await client.setSleeper(clock.sleeper)

        try await withCleanup {
            let connectTask = Task {
                try await client.connect(transport: transport)
            }

            // 1. Standalone GET enters requestModifier; advance virtual clock 6s past connectTimeout (5s).
            // The connectTimeout timer wakes and suspends on active authorization for initialize's ID.
            #expect(await eventually { getModifierEntered.withLock { $0 } })
            clock.advance(by: .seconds(6))
            #expect(await eventually { await transport.authorizationWaiterCount >= 1 })
            await getModifierGate.open()

            // 2. Standalone GET enters authorizer.authorizationHeaders; advance another 6s past the
            // re-armed connectTimeout deadline (total virtual elapsed: 15s, 3x connectTimeout).
            #expect(await eventually { authorizer.getAuthEntered.withLock { $0 } })
            clock.advance(by: .seconds(6))
            #expect(await eventually { await transport.authorizationWaiterCount >= 1 })
            await authorizer.getAuthGate.open()

            _ = try await connectTask.value
        } cleanup: {
            await getModifierGate.open()
            await authorizer.getAuthGate.open()
            await client.disconnect()
        }
    }

    @Test("send(initialize) cleanup does not delete active standalone GET authorization state")
    func sendInitializeCleanupPreservesActiveStandaloneGETAuthorization() async throws {
        // Reproduces F9 deterministically: pauses send(initialize) right before its cleanup defer
        // so inFlightPosts[initID] is guaranteed still present when Client sends
        // notifications/initialized and standalone GET enters requestModifier and calls
        // beginAuthorization(for: initID). Releasing send(initialize)'s defer while GET's
        // requestModifier is still suspended must clear inFlightPosts[initID] without deleting
        // active authorizations[initID] or prematurely expiring connectTimeout.
        let key = UUID().uuidString
        let clock = TestClock()
        let capturedInitID = Mutex<ID?>(nil)
        let releaseInitCleanupGate = AuthorizerGate()
        let getModifierEntered = Mutex(false)
        let getModifierGate = AuthorizerGate()

        await IsolatedMockURLProtocol.setHandler(key: key) { request in
            if request.httpMethod == "GET" {
                return Self.reply(request, status: 405)
            }
            let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
            if object["method"] == .string(Initialize.name) {
                return Self.reply(
                    request,
                    data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                    headers: [HTTPHeaderName.sessionID: "f9-session"])
            }
            return Self.reply(request, status: 202)
        }

        let transport = HTTPClientTransport(
            endpoint: endpoint,
            configuration: configuration(key: key),
            opensStandaloneStream: true,
            sessionIDWaitTimeout: .seconds(30)
        ) { request in
            if request.httpMethod == "GET" {
                getModifierEntered.withLock { $0 = true }
                await getModifierGate.wait()
            }
        }
        await transport.setClock { clock.now }
        await transport.setSleeper(clock.sleeper)
        await transport.setBeforeInFlightPostCleanup { id in
            capturedInitID.withLock { $0 = id }
            await releaseInitCleanupGate.wait()
        }

        var clientConfig = Client.Configuration.handshake
        clientConfig.connectTimeout = .seconds(5)
        let client = Client(info: .init(name: "f9-race", version: "1"), configuration: clientConfig)
        await client.setSleeper(clock.sleeper)

        try await withCleanup {
            let connectTask = Task {
                try await client.connect(transport: transport)
            }

            // 1. Both conditions hold simultaneously: send(initialize) is paused before its defer
            // (inFlightPosts[initID] is still active) AND standalone GET has entered requestModifier.
            #expect(await eventually { capturedInitID.withLock { $0 != nil } && getModifierEntered.withLock { $0 } })
            let initID = try #require(capturedInitID.withLock { $0 })
            #expect(await transport.hasInFlightPost(for: initID))

            // 2. Release send(initialize)'s defer while standalone GET's requestModifier is still
            // suspended, verify inFlightPosts[initID] clears, then advance past connectTimeout (5s).
            await releaseInitCleanupGate.open()
            #expect(await eventually { await !transport.hasInFlightPost(for: initID) })
            clock.advance(by: .seconds(6))
            #expect(await eventually { await transport.authorizationWaiterCount >= 1 })

            // 3. Release GET's requestModifier; connect() must succeed without timing out.
            await getModifierGate.open()
            _ = try await connectTask.value
        } cleanup: {
            await releaseInitCleanupGate.open()
            await getModifierGate.open()
            await client.disconnect()
        }
    }

    @Test("sessionIDWaitTimeout: .zero and non-handshake notifications/initialized do not wait on a gated GET")
    func zeroTimeoutAndNonHandshakeInitializedDoNotWaitOnGatedGET() async throws {
        // Case 1: sessionIDWaitTimeout: .zero skips waiting on a gated standalone GET after handshake.
        do {
            let key = UUID().uuidString
            let getGate = AuthorizerGate()
            let getEntered = Locked(false)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    return Self.reply(request, status: 405)
                }
                let object = try JSONDecoder().decode(Value.self, from: Self.body(of: request)).objectValue ?? [:]
                if object["method"] == .string(Initialize.name) {
                    return Self.reply(
                        request,
                        data: try Self.response(object["id"] ?? .null, result: Self.initializeResult),
                        headers: [HTTPHeaderName.sessionID: "zero-bypass-session"])
                }
                return Self.reply(request, status: 202)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .zero
            ) { request in
                if request.httpMethod == "GET" {
                    getEntered.withLock { $0 = true }
                    await getGate.wait()
                }
            }
            let client = Client(info: .init(name: "zero-bypass", version: "1"), configuration: .handshake)

            try await withCleanup {
                _ = try await client.connect(transport: transport)
                #expect(await eventually { getEntered.withLock { $0 } })
            } cleanup: {
                await getGate.open()
                await client.disconnect()
            }
        }

        // Case 2: Non-handshake direct notifications/initialized (priorHandshakeState == .none) does not
        // wait on a gated standalone GET even with a long sessionIDWaitTimeout.
        do {
            let key = UUID().uuidString
            let getGate = AuthorizerGate()
            let getEntered = Locked(false)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    return Self.reply(request, status: 405)
                }
                return Self.reply(request, status: 202, headers: [HTTPHeaderName.sessionID: "direct-bypass-session"])
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration(key: key),
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(3600),
                protocolVersion: Version.v2025_11_25
            ) { request in
                if request.httpMethod == "GET" {
                    getEntered.withLock { $0 = true }
                    await getGate.wait()
                }
            }

            try await withCleanup {
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(await eventually { getEntered.withLock { $0 } })
            } cleanup: {
                await getGate.open()
                await transport.disconnect()
            }
        }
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
