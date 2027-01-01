@preconcurrency import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if swift(>=6.1)

    // MARK: - Test trait

    /// A test trait that automatically manages the mock URL protocol handler for HTTP client transport tests.
    struct HTTPClientTransportTestSetupTrait: TestTrait, TestScoping {
        func provideScope(
            for test: Test, testCase: Test.Case?,
            performing function: @Sendable () async throws -> Void
        ) async throws {
            // Clear handler before test
            await MockURLProtocol.requestHandlerStorage.clearHandler()

            // Execute the test
            try await function()

            // Clear handler after test
            await MockURLProtocol.requestHandlerStorage.clearHandler()
        }
    }

    extension Trait where Self == HTTPClientTransportTestSetupTrait {
        static var httpClientTransportSetup: Self { Self() }
    }

    // MARK: - Mock Handler Registry Actor

    actor RequestHandlerStorage {
        var requestHandler:
            (@Sendable (URLRequest) async throws -> (HTTPURLResponse, Data))?
        private var callCounts: [URL: Int] = [:]
        /// Whether a 3xx response with a `Location` is reported as a redirect;
        /// see ``simulateRedirects()``.
        private(set) var redirects = false

        /// Reports the handler's 3xx responses that have a `Location` as
        /// redirects, until the handler is cleared. The proposed request keeps
        /// every header of the redirected one, as swift-corelibs-foundation's
        /// does. Apple platforms only: swift-corelibs-foundation traps when a
        /// `URLProtocol` reports a redirect.
        func simulateRedirects() {
            redirects = true
        }

        func setHandler(
            _ handler: @Sendable @escaping (URLRequest) async throws -> (HTTPURLResponse, Data)
        ) {
            requestHandler = handler
        }

        func clearHandler() {
            requestHandler = nil
            callCounts = [:]
            redirects = false
        }

        func executeHandler(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            guard let handler = requestHandler else {
                throw NSError(
                    domain: "MockURLProtocolError", code: 0,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No request handler set"
                    ])
            }
            if let url = request.url {
                callCounts[url, default: 0] += 1
            }
            return try await handler(request)
        }

        func callCount(for url: URL) -> Int {
            callCounts[url, default: 0]
        }
    }

    // MARK: - Helper Methods

    extension URLRequest {
        fileprivate func readBody() -> Data? {
            if let httpBodyData = self.httpBody {
                return httpBodyData
            }

            guard let bodyStream = self.httpBodyStream else { return nil }
            bodyStream.open()
            defer { bodyStream.close() }

            let bufferSize: Int = 4096
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }

            var data = Data()
            while bodyStream.hasBytesAvailable {
                let bytesRead = bodyStream.read(buffer, maxLength: bufferSize)
                data.append(buffer, count: bytesRead)
            }
            return data
        }
    }

    // MARK: - Mock URL Protocol

    final class MockURLProtocol: URLProtocol {
        static let requestHandlerStorage = RequestHandlerStorage()

        static func setHandler(
            _ handler: @Sendable @escaping (URLRequest) async throws -> (HTTPURLResponse, Data)
        ) async {
            await requestHandlerStorage.setHandler { request in
                try await handler(request)
            }
        }

        func executeHandler(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            return try await Self.requestHandlerStorage.executeHandler(for: request)
        }

        override class func canInit(with request: URLRequest) -> Bool {
            return true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            return request
        }

        /// Ends the client calls at `stopLoading()`: see ``URLProtocolStop``.
        private let stop = URLProtocolStop()

        override func startLoading() {
            let loader = SendableURLProtocol(self)
            Task { await loader.value.load() }
        }

        private func load() async {
            do {
                let (response, data) = try await executeHandler(for: request)
                #if !canImport(FoundationNetworking)
                    if await Self.requestHandlerStorage.redirects, (300..<400).contains(response.statusCode),
                        let location = response.value(forHTTPHeaderField: "Location"),
                        let target = URL(string: location, relativeTo: request.url)?.absoluteURL
                    {
                        var next = request
                        next.url = target
                        // URLSession stops this loading and starts the request
                        // its delegate returns.
                        stop.ifLoading(self) { [self] in
                            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                        }
                        return
                    }
                #endif
                stop.ifLoading(self) { [self] in client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
                stop.ifLoading(self) { [self] in client?.urlProtocol(self, didLoad: data) }
                stop.ifLoading(self) { [self] in client?.urlProtocolDidFinishLoading(self) }
            } catch {
                stop.ifLoading(self) { [self] in client?.urlProtocol(self, didFailWithError: error) }
            }
        }

        override func stopLoading() {
            stop.stop()
        }

        static func verifyCallCounts(
            _ expected: [URL: Int],
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            for (url, expectedCount) in expected {
                let actual = await requestHandlerStorage.callCount(for: url)
                #expect(
                    actual == expectedCount,
                    "Expected \(expectedCount) call(s) to \(url.lastPathComponent), got \(actual)",
                    sourceLocation: sourceLocation
                )
            }
        }
    }

    // MARK: -

    @Suite("HTTP Client Transport Tests", .serialized)
    struct HTTPClientTransportTests {
        let testEndpoint = URL(string: "https://localhost:8080/test")!

        private func sendSSE(_ payload: Data, limit: Int) async throws -> [Data] {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            await MockURLProtocol.requestHandlerStorage.setHandler { [testEndpoint] _ in
                let response = HTTPURLResponse(url: testEndpoint, statusCode: 200,
                    httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
                return (response, payload)
            }
            let transport = HTTPClientTransport(endpoint: testEndpoint, configuration: configuration,
                maximumMessageLength: limit, opensStandaloneStream: false)
            try await transport.connect()
            do {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping","id":1}"#.utf8))
            } catch {
                await transport.disconnect()
                throw error
            }
            await transport.disconnect()
            var messages: [Data] = []
            for try await message in await transport.receive() { messages.append(message) }
            return messages
        }

        @Test("A custom SSE line limit fails with its exact error", .httpClientTransportSetup)
        func customSSELineLimit() async {
            let bytes = Data(repeating: 0x61, count: 1025)
            await #expect(throws: MCPError.internalError("SSE line longer than 1024 bytes")) {
                _ = try await sendSSE(bytes, limit: 1024)
            }
        }

        @Test("A custom SSE event limit includes joined line feeds", .httpClientTransportSetup)
        func customSSEEventLimit() async {
            let line = "data: " + String(repeating: "a", count: 512) + "\n"
            await #expect(throws: MCPError.internalError("SSE event data longer than 1024 bytes")) {
                _ = try await sendSSE(Data((line + line + "\n").utf8), limit: 1024)
            }
        }

        @Test("Raised and unlimited SSE limits accept more than 16 MiB", .httpClientTransportSetup,
              arguments: [20 << 20, Int.max])
        func raisedSSELimit(limit: Int) async throws {
            var data = Data(#"{"jsonrpc":"2.0","result":{},"id":1}"#.utf8)
            data.append(Data(repeating: 0x20, count: (16 << 20) + 1))
            var payload = Data("data: ".utf8)
            payload.append(data)
            payload.append(Data("\n\n".utf8))
            #expect(try await sendSSE(payload, limit: limit) == [data])
        }

        @Test("Custom oversize markers prevent resumption without classifying unrelated errors")
        func customOversizeMarker() {
            for subject in ["SSE line", "SSE event data"] {
                let error = MCPError.internalError("\(subject) longer than 1024 bytes")
                #expect(HTTPClientTransport.isOversizedEvent(error))
            }
            #expect(!HTTPClientTransport.isOversizedEvent(MCPError.internalError("unrelated")))
            #expect(!HTTPClientTransport.isOversizedEvent(
                MCPError.internalError("JSON response body longer than 1024 bytes")))
        }

        @Test("SSE event data at the joined LF boundary is delivered", .httpClientTransportSetup)
        func joinedEventBoundary() async throws {
            let json = #"{"jsonrpc":"2.0","result":{},"id":1}"#
            let first = json + String(repeating: " ", count: 511 - json.utf8.count)
            let second = String(repeating: " ", count: 512)
            let payload = Data(("data: " + first + "\ndata: " + second + "\n\n").utf8)
            #expect(try await sendSSE(payload, limit: 1024) == [Data((first + "\n" + second).utf8)])
        }

        @Test("Peer error bodies respect the configured limit", .httpClientTransportSetup,
              arguments: [500, 600, (1 << 20) + 1], [true, false])
        func peerErrorLimit(length: Int, hasContentLength: Bool) async throws {
            var body = Data(#"{"jsonrpc":"2.0","error":{"code":-32602,"message":"peer"},"id":1}"#.utf8)
            body.append(Data(repeating: 0x20, count: length - body.count))
            let expected = body
            await MockURLProtocol.requestHandlerStorage.setHandler { [testEndpoint] _ in
                var headers = ["Content-Type": "application/json"]
                if hasContentLength { headers["Content-Length"] = String(length) }
                return (HTTPURLResponse(url: testEndpoint, statusCode: 400, httpVersion: "HTTP/1.1",
                                        headerFields: headers)!, expected)
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let limit = length > 1 << 20 ? 16 << 20 : 512
            let transport = HTTPClientTransport(endpoint: testEndpoint, configuration: config,
                maximumMessageLength: limit, opensStandaloneStream: false)
            try await transport.connect()
            let request = Data(#"{"jsonrpc":"2.0","method":"ping","id":1}"#.utf8)
            if length <= 512 {
                try await transport.send(request)
                await transport.disconnect()
                var messages: [Data] = []
                for try await data in await transport.receive() { messages.append(data) }
                #expect(messages == [expected])
            } else {
                await #expect {
                    try await transport.send(request)
                } throws: { error in
                    guard case .transportError(let underlying) = error as? MCPError else { return false }
                    return (underlying as? HTTPStatusError)?.statusCode == 400
                }
                await transport.disconnect()
                var messages: [Data] = []
                for try await data in await transport.receive() { messages.append(data) }
                #expect(messages.isEmpty)
            }
        }

        @Test(
            "Peer error bodies exceeding Value.maximumCodingDepth fall through to HTTPStatusError",
            .httpClientTransportSetup,
            arguments: [Value.maximumCodingDepth, Value.maximumCodingDepth + 1, 480])
        func peerErrorDepthLimit(totalDepth: Int) async throws {
            // Outer response object (1) + `error` object (2) + `data` nested objects (totalDepth - 2).
            let innerDepth = totalDepth - 2
            let nestedData =
                String(repeating: #"{"a":"#, count: innerDepth) + "1" + String(repeating: "}", count: innerDepth)
            let expected = Data(
                #"{"jsonrpc":"2.0","error":{"code":-32602,"message":"peer","data":\#(nestedData)},"id":1}"#.utf8)
            await MockURLProtocol.requestHandlerStorage.setHandler { [testEndpoint] _ in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 400, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, expected)
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: testEndpoint, configuration: config, opensStandaloneStream: false)
            try await transport.connect()
            let request = Data(#"{"jsonrpc":"2.0","method":"ping","id":1}"#.utf8)
            if totalDepth <= Value.maximumCodingDepth {
                try await transport.send(request)
                await transport.disconnect()
                var messages: [Data] = []
                for try await data in await transport.receive() { messages.append(data) }
                #expect(messages == [expected])
            } else {
                await #expect {
                    try await transport.send(request)
                } throws: { error in
                    guard case .transportError(let underlying) = error as? MCPError else { return false }
                    return (underlying as? HTTPStatusError)?.statusCode == 400
                }
                await transport.disconnect()
                var messages: [Data] = []
                for try await data in await transport.receive() { messages.append(data) }
                #expect(messages.isEmpty)
            }
        }

        @Test("The request modifier trailing closure forwards the limit")
        func modifierForwardsLimit() async {
            let transport = HTTPClientTransport(endpoint: testEndpoint, maximumMessageLength: 512) { request in
                request.setValue("test", forHTTPHeaderField: "X-Test")
            }
            #expect(await transport.maximumMessageLength == 512)
        }

        @Test("A primed POST over a custom limit never resumes", .httpClientTransportSetup,
              arguments: [true, false])
        func primedCustomLimitDoesNotResume(eventData: Bool) async throws {
            let gets = Mutex<Int>(0)
            await MockURLProtocol.requestHandlerStorage.setHandler { [testEndpoint] request in
                if request.httpMethod == "GET" { gets.withLock { $0 += 1 } }
                let oversized = eventData
                    ? String(repeating: "data: " + String(repeating: "a", count: 512) + "\n", count: 2) + "\n"
                    : String(repeating: "a", count: 1025)
                let text = "id: priming\nretry: 10\ndata: \n\n" + oversized
                return (HTTPURLResponse(url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"])!, Data(text.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(endpoint: testEndpoint, configuration: config,
                maximumMessageLength: 1024, opensStandaloneStream: false)
            try await transport.connect()
            let detail = eventData ? "SSE event data longer than 1024 bytes" : "SSE line longer than 1024 bytes"
            await #expect(throws: MCPError.internalError(detail)) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping","id":1}"#.utf8))
            }
            #expect(gets.withLock { $0 } == 0)
            await transport.disconnect()
        }

        @Test("Connect and Disconnect", .httpClientTransportSetup)
        func testConnectAndDisconnect() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )

            try await transport.connect()
            await transport.disconnect()
        }

        @Test("Send and Receive JSON Response", .httpClientTransportSetup)
        func testSendAndReceiveJSON() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            let messageData = #"{"jsonrpc":"2.0","method":"initialize","id":1}"#.data(using: .utf8)!
            let responseData = #"{"jsonrpc":"2.0","result":{},"id":1}"#.data(using: .utf8)!

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                #expect(request.url == testEndpoint)
                #expect(request.httpMethod == "POST")
                #expect(request.readBody() == messageData)
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                #expect(
                    request.value(forHTTPHeaderField: "Accept")
                        == "application/json, text/event-stream"
                )

                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, responseData)
            }

            try await transport.send(messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let receivedData = try await iterator.next()

            #expect(receivedData == responseData)
        }

        @Test("A request cancelled before its POST starts is not sent", .httpClientTransportSetup)
        func testCancelBeforeSend() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: testEndpoint, configuration: configuration, opensStandaloneStream: false, logger: nil)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            await MockURLProtocol.requestHandlerStorage.setHandler { [testEndpoint] _ in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, Data(#"{"jsonrpc":"2.0","result":{},"id":7}"#.utf8))
            }
            let request = Data(#"{"jsonrpc":"2.0","method":"tools/list","id":7}"#.utf8)

            // At a handshake revision the client still sends notifications/cancelled.
            #expect(await transport.abandonRequest(.number(7)) == false)
            await #expect(throws: CancellationError.self) { try await transport.send(request) }
            #expect(await MockURLProtocol.requestHandlerStorage.callCount(for: testEndpoint) == 0)

            // The cancellation applies to one send only.
            try await transport.send(request)
            #expect(await MockURLProtocol.requestHandlerStorage.callCount(for: testEndpoint) == 1)
        }

        @Test(
            "abandonRequest of id 1 doesn't abort the POST of id \"1\"", .httpClientTransportSetup,
            .timeLimit(.minutes(1)))
        func testAbandonRequestMatchesTypedID() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: testEndpoint, configuration: configuration, opensStandaloneStream: false, logger: nil)
            try await transport.connect()
            defer { Task { await transport.disconnect() } }

            let (started, markStarted) = AsyncStream<Void>.makeStream()
            let (release, open) = AsyncStream<Void>.makeStream()
            let answer = Data(#"{"jsonrpc":"2.0","result":{},"id":"1"}"#.utf8)
            await MockURLProtocol.requestHandlerStorage.setHandler { [testEndpoint] _ in
                markStarted.yield()
                for await _ in release { break }
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, answer)
            }

            let post = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"tools/list","id":"1"}"#.utf8))
            }
            var startedPosts = started.makeAsyncIterator()
            await startedPosts.next()

            // Its result says whether Client still sends notifications/cancelled;
            // this test checks only which POST the abandonment applies to.
            _ = await transport.abandonRequest(.number(1))
            open.finish()
            try await post.value
            var messages = await transport.receive().makeAsyncIterator()
            #expect(try await messages.next() == answer)

            // The abandoned request is the one with the number id.
            await #expect(throws: CancellationError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"tools/list","id":1}"#.utf8))
            }
            #expect(await MockURLProtocol.requestHandlerStorage.callCount(for: testEndpoint) == 1)
        }

        @Test("Send and Receive Session ID", .httpClientTransportSetup)
        func testSendAndReceiveSessionID() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            let messageData = #"{"jsonrpc":"2.0","method":"initialize","id":1}"#.data(using: .utf8)!
            let newSessionID = "session-12345"

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                #expect(request.value(forHTTPHeaderField: "MCP-Session-Id") == nil)
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "MCP-Session-Id": newSessionID,
                    ])!
                return (response, Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
            }

            try await transport.send(messageData)

            let storedSessionID = await transport.sessionID
            #expect(storedSessionID == newSessionID)
        }

        @Test("Send With Existing Session ID", .httpClientTransportSetup)
        func testSendWithExistingSessionID() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            let initialSessionID = "existing-session-abc"
            let firstMessageData = #"{"jsonrpc":"2.0","method":"initialize","id":1}"#.data(
                using: .utf8)!
            let secondMessageData = #"{"jsonrpc":"2.0","method":"ping","id":2}"#.data(
                using: .utf8)!

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                #expect(request.readBody() == firstMessageData)
                #expect(request.value(forHTTPHeaderField: "MCP-Session-Id") == nil)
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "MCP-Session-Id": initialSessionID,
                    ])!
                return (response, Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
            }
            try await transport.send(firstMessageData)
            #expect(await transport.sessionID == initialSessionID)

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                #expect(request.readBody() == secondMessageData)
                #expect(request.value(forHTTPHeaderField: "MCP-Session-Id") == initialSessionID)

                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, Data())
            }
            try await transport.send(secondMessageData)

            #expect(await transport.sessionID == initialSessionID)
        }

        @Test("HTTP 404 Not Found Error", .httpClientTransportSetup)
        func testHTTPNotFoundError() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":3}"#.data(using: .utf8)!

            // Set up the handler BEFORE creating the transport
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data("Not Found".utf8))
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            do {
                try await transport.send(messageData)
                Issue.record("Expected send to throw an error for 404")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect(message?.contains("Endpoint not found") ?? false)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }
        }

        @Test("HTTP 500 Server Error", .httpClientTransportSetup)
        func testHTTPServerError() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":4}"#.data(using: .utf8)!

            // Set up the handler BEFORE creating the transport
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data("Server Error".utf8))
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            do {
                try await transport.send(messageData)
                Issue.record("Expected send to throw an error for 500")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect(message?.contains("Server error: 500") ?? false)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }
        }

        @Test("HTTP 400 Bad Request Error", .httpClientTransportSetup)
        func testHTTPBadRequestError() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":40}"#.data(using: .utf8)!

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (_: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 400, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data("Bad Request".utf8))
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            do {
                try await transport.send(messageData)
                Issue.record("Expected send to throw an error for 400")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect(message?.contains("Bad request") ?? false)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }
        }

        @Test("HTTP 401 Unauthorized Error Without OAuth", .httpClientTransportSetup)
        func testHTTPUnauthorizedErrorWithoutOAuth() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":41}"#.data(using: .utf8)!

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (_: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint,
                    statusCode: 401,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "WWW-Authenticate": "Bearer scope=\"files:read\""
                    ])!
                return (response, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            do {
                try await transport.send(messageData)
                Issue.record("Expected send to throw an error for 401 without OAuth")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect((underlying as? HTTPStatusError)?.statusCode == 401)
                #expect((underlying as? HTTPStatusError)?.value(forHeader: "www-authenticate") == #"Bearer scope="files:read""#)
                #expect(message?.contains("Authentication required") ?? false)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }
        }

        @Test("HTTP 403 Forbidden Error Without OAuth", .httpClientTransportSetup)
        func testHTTPForbiddenErrorWithoutOAuth() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":42}"#.data(using: .utf8)!

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (_: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint,
                    statusCode: 403,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "WWW-Authenticate":
                            "Bearer error=\"insufficient_scope\", scope=\"files:write\""
                    ])!
                return (response, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            do {
                try await transport.send(messageData)
                Issue.record("Expected send to throw an error for 403 without OAuth")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect(message?.contains("Access forbidden") ?? false)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }
        }

        @Test("OAuth scope step-up retries after 403 insufficient_scope", .httpClientTransportSetup)
        func testOAuthStepUpRetryAfter403InsufficientScope() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let testEndpoint = URL(string: "https://localhost:8080/step-up")!
            let resourceMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-protected-resource/step-up")!
            let asMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-authorization-server/auth")!
            let tokenEndpointURL = URL(string: "https://localhost:8080/oauth/token")!
            let finalResponseData = #"{"jsonrpc":"2.0","result":{"ok":true},"id":43}"#.data(
                using: .utf8)!

            actor CallTracker {
                var tokenCalls = 0

                func nextTokenCall() -> Int {
                    tokenCalls += 1
                    return tokenCalls
                }
            }
            let tracker = CallTracker()

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [tracker, testEndpoint, resourceMetadataURL, asMetadataURL, tokenEndpointURL, finalResponseData] request in
                guard let url = request.url else {
                    throw NSError(
                        domain: "MockURLProtocolError",
                        code: 0,
                        userInfo: [NSLocalizedDescriptionKey: "Missing request URL"])
                }

                switch url {
                case testEndpoint:
                    switch request.value(forHTTPHeaderField: "Authorization") {
                    case nil:
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: [
                                "WWW-Authenticate":
                                    "Bearer resource_metadata=\"\(resourceMetadataURL.absoluteString)\", scope=\"files:read\""
                            ])!
                        return (response, Data())

                    case "Bearer access-token-read":
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 403,
                            httpVersion: "HTTP/1.1",
                            headerFields: [
                                "WWW-Authenticate":
                                    "Bearer error=\"insufficient_scope\", scope=\"files:write\", resource_metadata=\"\(resourceMetadataURL.absoluteString)\", error_description=\"Additional file write permission required\""
                            ])!
                        return (response, Data())

                    case "Bearer access-token-read-write":
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!
                        return (response, finalResponseData)

                    default:
                        throw NSError(
                            domain: "MockURLProtocolError",
                            code: 0,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Unexpected Authorization value: \(request.value(forHTTPHeaderField: "Authorization") ?? "<none>")"
                            ])
                    }

                case resourceMetadataURL:
                    let metadata =
                        #"{ "authorization_servers": ["https://localhost:8080/auth"], "scopes_supported": ["files:read","files:write"] }"#
                        .data(using: .utf8)!
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (response, metadata)

                case asMetadataURL:
                    let metadata = #"{ "issuer": "https://localhost:8080/auth", "token_endpoint": "https://localhost:8080/oauth/token" }"#
                        .data(using: .utf8)!
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (response, metadata)

                case tokenEndpointURL:
                    let tokenCall = await tracker.nextTokenCall()
                    let body = String(data: request.readBody() ?? Data(), encoding: .utf8) ?? ""
                    #expect(body.contains("grant_type=client_credentials"))
                    #expect(body.contains("client_id=test-client"))
                    #expect(body.contains("resource=https%3A%2F%2Flocalhost%3A8080%2Fstep-up"))

                    if tokenCall == 1 {
                        #expect(body.contains("scope=files%3Aread"))
                        let tokenResponse =
                            #"{ "access_token": "access-token-read", "token_type": "Bearer", "expires_in": 3600 }"#
                            .data(using: .utf8)!
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!
                        return (response, tokenResponse)
                    }

                    #expect(tokenCall == 2)
                    #expect(body.contains("scope=files%3Aread%20files%3Awrite"))
                    let tokenResponse =
                        #"{ "access_token": "access-token-read-write", "token_type": "Bearer", "expires_in": 3600 }"#
                        .data(using: .utf8)!
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (response, tokenResponse)

                default:
                    throw NSError(
                        domain: "MockURLProtocolError",
                        code: 0,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unexpected URL: \(url.absoluteString)"
                        ])
                }
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(
                    configuration: .clientCredentials(authentication: .publicClient(clientID: "test-client"))),
                logger: nil
            )

            try await transport.connect()
            let messageData = #"{"jsonrpc":"2.0","method":"ping","id":43}"#.data(using: .utf8)!
            try await transport.send(messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == finalResponseData)
            #expect(await tracker.tokenCalls == 2)

            await transport.disconnect()
        }

        @Test("OAuth scope upgrade tracking is scoped per operation", .httpClientTransportSetup)
        func testOAuthScopeUpgradeTrackingPerOperation() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let testEndpoint = URL(string: "https://localhost:8080/operation-tracking")!
            let resourceMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-protected-resource/operation-tracking")!
            let asMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-authorization-server/auth")!
            let tokenEndpointURL = URL(string: "https://localhost:8080/oauth/token")!
            let finalResponseData = #"{"jsonrpc":"2.0","result":{"ok":true},"id":62}"#.data(
                using: .utf8)!

            actor CallTracker {
                var tokenCalls = 0
                var opAForbiddenCalls = 0
                var opBForbiddenCalls = 0

                func nextTokenCall() -> Int {
                    tokenCalls += 1
                    return tokenCalls
                }

                func incrementOpAForbiddenCalls() {
                    opAForbiddenCalls += 1
                }

                func incrementOpBForbiddenCalls() {
                    opBForbiddenCalls += 1
                }
            }
            let tracker = CallTracker()

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [tracker, testEndpoint, resourceMetadataURL, asMetadataURL, tokenEndpointURL, finalResponseData] request in
                guard let url = request.url else {
                    throw NSError(
                        domain: "MockURLProtocolError",
                        code: 0,
                        userInfo: [NSLocalizedDescriptionKey: "Missing request URL"])
                }

                switch url {
                case testEndpoint:
                    let body = String(data: request.readBody() ?? Data(), encoding: .utf8) ?? ""
                    let isOperationA = body.contains(#""method":"tools/callA""#)
                    let isOperationB = body.contains(#""method":"tools/callB""#)
                    let authorization = request.value(forHTTPHeaderField: "Authorization")

                    if authorization == nil {
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: [
                                "WWW-Authenticate":
                                    "Bearer resource_metadata=\"\(resourceMetadataURL.absoluteString)\", scope=\"files:read\""
                            ])!
                        return (response, Data())
                    }

                    if isOperationA {
                        if authorization == "Bearer access-token-read"
                            || authorization == "Bearer access-token-read-write"
                        {
                            await tracker.incrementOpAForbiddenCalls()
                            let response = HTTPURLResponse(
                                url: url,
                                statusCode: 403,
                                httpVersion: "HTTP/1.1",
                                headerFields: [
                                    "WWW-Authenticate":
                                        "Bearer error=\"insufficient_scope\", scope=\"files:write\", resource_metadata=\"\(resourceMetadataURL.absoluteString)\""
                                ])!
                            return (response, Data())
                        }

                        throw NSError(
                            domain: "MockURLProtocolError",
                            code: 0,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Unexpected Authorization for opA: \(authorization ?? "<none>")"
                            ])
                    }

                    if isOperationB {
                        if authorization == "Bearer access-token-read-write" {
                            await tracker.incrementOpBForbiddenCalls()
                            let response = HTTPURLResponse(
                                url: url,
                                statusCode: 403,
                                httpVersion: "HTTP/1.1",
                                headerFields: [
                                    "WWW-Authenticate":
                                        "Bearer error=\"insufficient_scope\", scope=\"files:write\", resource_metadata=\"\(resourceMetadataURL.absoluteString)\""
                                ])!
                            return (response, Data())
                        }

                        if authorization == "Bearer access-token-opb" {
                            let response = HTTPURLResponse(
                                url: url,
                                statusCode: 200,
                                httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "application/json"])!
                            return (response, finalResponseData)
                        }

                        throw NSError(
                            domain: "MockURLProtocolError",
                            code: 0,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Unexpected Authorization for opB: \(authorization ?? "<none>")"
                            ])
                    }

                    throw NSError(
                        domain: "MockURLProtocolError",
                        code: 0,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unexpected request body: \(body)"
                        ])

                case resourceMetadataURL:
                    let metadata =
                        #"{ "authorization_servers": ["https://localhost:8080/auth"], "scopes_supported": ["files:read","files:write"] }"#
                        .data(using: .utf8)!
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (response, metadata)

                case asMetadataURL:
                    let metadata = #"{ "issuer": "https://localhost:8080/auth", "token_endpoint": "https://localhost:8080/oauth/token" }"#
                        .data(using: .utf8)!
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (response, metadata)

                case tokenEndpointURL:
                    let tokenCall = await tracker.nextTokenCall()
                    let body = String(data: request.readBody() ?? Data(), encoding: .utf8) ?? ""
                    #expect(body.contains("grant_type=client_credentials"))
                    #expect(body.contains("client_id=test-client"))
                    #expect(
                        body.contains(
                            "resource=https%3A%2F%2Flocalhost%3A8080%2Foperation-tracking")
                    )

                    switch tokenCall {
                    case 1:
                        #expect(body.contains("scope=files%3Aread"))
                        let tokenResponse =
                            #"{ "access_token": "access-token-read", "token_type": "Bearer", "expires_in": 3600 }"#
                            .data(using: .utf8)!
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!
                        return (response, tokenResponse)

                    case 2:
                        #expect(body.contains("scope=files%3Aread%20files%3Awrite"))
                        let tokenResponse =
                            #"{ "access_token": "access-token-read-write", "token_type": "Bearer", "expires_in": 3600 }"#
                            .data(using: .utf8)!
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!
                        return (response, tokenResponse)

                    case 3:
                        #expect(body.contains("scope=files%3Aread%20files%3Awrite"))
                        let tokenResponse =
                            #"{ "access_token": "access-token-opb", "token_type": "Bearer", "expires_in": 3600 }"#
                            .data(using: .utf8)!
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!
                        return (response, tokenResponse)

                    default:
                        throw NSError(
                            domain: "MockURLProtocolError",
                            code: 0,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Unexpected token call count: \(tokenCall)"
                            ])
                    }

                default:
                    throw NSError(
                        domain: "MockURLProtocolError",
                        code: 0,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unexpected URL: \(url.absoluteString)"
                        ])
                }
            }

            var oauthConfiguration = OAuthConfiguration.clientCredentials(
                authentication: .publicClient(clientID: "test-client"))
            oauthConfiguration.authorizationLimits = .init(maximumAuthorizationAttempts: 8, maximumScopeUpgradeAttempts: 1)

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            let operationAData = #"{"jsonrpc":"2.0","method":"tools/callA","id":61}"#.data(
                using: .utf8)!
            do {
                try await transport.send(operationAData)
                Issue.record("Expected operation A to fail after scope-upgrade retry limit")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect(message?.contains("Access forbidden") ?? false)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            let operationBData = #"{"jsonrpc":"2.0","method":"tools/callB","id":62}"#.data(
                using: .utf8)!
            try await transport.send(operationBData)

            let received = try await iterator.next()
            #expect(received == finalResponseData)

            #expect(await tracker.tokenCalls == 3)
            #expect(await tracker.opAForbiddenCalls == 2)
            #expect(await tracker.opBForbiddenCalls == 1)

            await transport.disconnect()
        }

        @Test("Session Expired Error (404 with Session ID)", .httpClientTransportSetup)
        func testSessionExpiredError() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let initialSessionID = "expired-session-xyz"
            let firstMessageData = #"{"jsonrpc":"2.0","method":"initialize","id":1}"#.data(
                using: .utf8)!
            let secondMessageData = #"{"jsonrpc":"2.0","method":"ping","id":2}"#.data(
                using: .utf8)!

            // Set up the first handler BEFORE creating the transport
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, initialSessionID] (request: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "MCP-Session-Id": initialSessionID,
                    ])!
                return (response, Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
            }

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )
            try await transport.connect()

            try await transport.send(firstMessageData)
            #expect(await transport.sessionID == initialSessionID)

            // Set up the second handler for the 404 response
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, initialSessionID] (request: URLRequest) in
                #expect(request.value(forHTTPHeaderField: "MCP-Session-Id") == initialSessionID)
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data("Not Found".utf8))
            }

            do {
                try await transport.send(secondMessageData)
                Issue.record("Expected send to throw session expired error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let message: String? = underlying.localizedDescription
                #expect((underlying as? HTTPStatusError)?.isSessionExpired == true)
                #expect(message?.contains("Session expired") ?? false)
                #expect(await transport.sessionID == nil)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }
        }

        @Test("Receive Server-Sent Event (SSE)", .httpClientTransportSetup)
        func testReceiveSSE() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(1),
                protocolVersion: Version.latestHandshake,
                logger: nil
            )

            let eventString = "id: event1\ndata: {\"key\":\"value\"}\n\n"
            let sseEventData = eventString.data(using: .utf8)!

            // First, set up a handler for the initial POST that will provide a session ID
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/plain",
                        "Mcp-Session-Id": "test-session-123",
                    ])!
                return (response, Data())
            }

            // Connect and send a dummy message to get the session ID
            try await transport.connect()
            try await transport.send(Data())

            // Now set up the handler for the SSE GET request
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, sseEventData] (request: URLRequest) in  // sseEventData is now empty Data()
                #expect(request.url == testEndpoint)
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
                #expect(
                    request.value(forHTTPHeaderField: "MCP-Session-Id") == "test-session-123")

                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"])!

                return (response, sseEventData)  // Will return empty Data for SSE
            }

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            let expectedData = #"{"key":"value"}"#.data(using: .utf8)!
            let receivedData = try await iterator.next()

            #expect(receivedData == expectedData)

            await transport.disconnect()
        }

        @Test("Receive Server-Sent Event (SSE) (CR-NL)", .httpClientTransportSetup)
        func testReceiveSSE_CRNL() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .seconds(1),
                protocolVersion: Version.latestHandshake,
                logger: nil
            )

            let eventString = "id: event1\r\ndata: {\"key\":\"value\"}\r\n\n"
            let sseEventData = eventString.data(using: .utf8)!

            // First, set up a handler for the initial POST that will provide a session ID
            // Use text/plain to prevent its (empty) body from being yielded to messageStream
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint] (request: URLRequest) in
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/plain",
                        "Mcp-Session-Id": "test-session-123",
                    ])!
                return (response, Data())
            }

            // Connect and send a dummy message to get the session ID
            try await transport.connect()
            try await transport.send(Data())

            // Now set up the handler for the SSE GET request
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, sseEventData] (request: URLRequest) in
                #expect(request.url == testEndpoint)
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
                #expect(
                    request.value(forHTTPHeaderField: "MCP-Session-Id") == "test-session-123")

                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"])!

                return (response, sseEventData)
            }

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            let expectedData = #"{"key":"value"}"#.data(using: .utf8)!
            let receivedData = try await iterator.next()

            #expect(receivedData == expectedData)

            await transport.disconnect()
        }

        @Test(
            "Client with HTTP Transport complete flow", .httpClientTransportSetup,
            .timeLimit(.minutes(2)))
        func testClientFlow() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                logger: nil
            )

            let client = Client(info: .init(name: "TestClient", version: "1.0.0"), configuration: .handshake)

            // Use an actor to track request sequence
            actor RequestTracker {
                enum RequestType {
                    case initialize
                    case callTool
                }

                private(set) var lastRequest: RequestType?

                func setRequest(_ type: RequestType) {
                    lastRequest = type
                }

                func getLastRequest() -> RequestType? {
                    return lastRequest
                }
            }

            let tracker = RequestTracker()

            // Setup mock responses
            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, tracker] (request: URLRequest) in
                switch request.httpMethod {
                case "GET":
                    #expect(
                        request.allHTTPHeaderFields?["Accept"]?.contains("text/event-stream")
                            == true)
                case "POST":
                    #expect(
                        request.allHTTPHeaderFields?["Accept"]?.contains("application/json")
                            == true
                    )
                default:
                    Issue.record(
                        "Unsupported HTTP method \(String(describing: request.httpMethod))")
                }

                #expect(request.url == testEndpoint)

                let bodyData = request.readBody()

                guard let bodyData = bodyData,
                    let json = try JSONSerialization.jsonObject(with: bodyData)
                        as? [String: Any],
                    let method = json["method"] as? String
                else {
                    throw NSError(
                        domain: "MockURLProtocolError", code: 0,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid JSON-RPC message \(#file):\(#line)"
                        ])
                }

                if method == "initialize" {
                    await tracker.setRequest(.initialize)

                    let requestID = json["id"] as! String
                    let result = Initialize.Result(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(tools: .init()),
                        serverInfo: .init(name: "Mock Server", version: "0.0.1"),
                        instructions: nil
                    )
                    let response = Initialize.response(id: .string(requestID), result: result)
                    let responseData = try JSONEncoder().encode(response)

                    let httpResponse = HTTPURLResponse(
                        url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (httpResponse, responseData)
                } else if method == "tools/call" {
                    // Verify initialize was called first
                    if let lastRequest = await tracker.getLastRequest(),
                        lastRequest != .initialize
                    {
                        #expect(Bool(false), "Initialize should be called before callTool")
                    }

                    await tracker.setRequest(.callTool)

                    let params = json["params"] as? [String: Any]
                    let toolName = params?["name"] as? String
                    #expect(toolName == "calculator")

                    let requestID = json["id"] as! String
                    let result = CallTool.Result(content: [.text("42")])
                    let response = CallTool.response(id: .string(requestID), result: result)
                    let responseData = try JSONEncoder().encode(response)

                    let httpResponse = HTTPURLResponse(
                        url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (httpResponse, responseData)
                } else if method == "notifications/initialized" {
                    // Ignore initialized notifications
                    let httpResponse = HTTPURLResponse(
                        url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    return (httpResponse, Data())
                } else {
                    throw NSError(
                        domain: "MockURLProtocolError", code: 0,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unexpected request method: \(method) \(#file):\(#line)"
                        ])
                }
            }

            // Step 1: Initialize client
            let initResult = try await client.connect(transport: transport)
            #expect(initResult.protocolVersion == Version.latestHandshake)
            #expect(initResult.capabilities.tools != nil)

            // Step 2: Call a tool
            let toolResult = try await client.callTool(name: "calculator")
            #expect(toolResult.content.count == 1)
            if case let .text(text, _, _) = toolResult.content[0] {
                #expect(text == "42")
            } else {
                #expect(Bool(false), "Expected text content")
            }

            // Step 3: Verify request sequence
            #expect(await tracker.getLastRequest() == .callTool)

            // Step 4: Disconnect
            await client.disconnect()
        }

        @Test(
            "An async requestModifier changes the request; its error fails the request",
            .httpClientTransportSetup)
        func testRequestModifier() async throws {
            let testEndpoint = URL(string: "https://api.example.com/mcp")!
            let testToken = "test-bearer-token-12345"

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, testToken] (request: URLRequest) in
                // Verify the Authorization header was added by the requestModifier
                #expect(
                    request.value(forHTTPHeaderField: "Authorization") == "Bearer \(testToken)")

                // Return a successful response
                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, Data())
            }

            // Create transport with requestModifier that adds Authorization header
            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                requestModifier: { request in
                    // A modifier may suspend, for example to read a credential.
                    await Task.yield()
                    request.addValue("Bearer \(testToken)", forHTTPHeaderField: "Authorization")
                },
                logger: nil
            )

            try await transport.connect()

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":5}"#.data(using: .utf8)!

            try await transport.send(messageData)
            await transport.disconnect()

            // A modifier that throws fails the request with its error, and
            // nothing is sent.
            struct CredentialUnavailable: Error {}
            let failing = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                requestModifier: { _ in throw CredentialUnavailable() },
                logger: nil
            )
            try await failing.connect()
            await #expect {
                try await failing.send(messageData)
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return underlying is CredentialUnavailable
            }
            await failing.disconnect()
        }

        @Test("OAuth client credentials performs discovery and retries after 401", .httpClientTransportSetup)
        func testOAuthClientCredentialsRetryAfter401() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthClientCredentialsRetryAfter401()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth scope selection falls back to scopes_supported when challenge scope is absent", .httpClientTransportSetup)
        func testOAuthScopeSelectionFallsBackToScopesSupportedWhenChallengeScopeMissing()
            async throws
        {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthScopeSelectionFallsBackToScopesSupported()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth omits scope parameter when challenge scope and scopes_supported are unavailable", .httpClientTransportSetup)
        func testOAuthScopeSelectionOmitsScopeWhenNoHintsAvailable() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthScopeOmittedWhenNoHints()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth includes canonical resource in both authorization and token requests", .httpClientTransportSetup)
        func testOAuthResourceParameterIncludedInAuthorizationAndTokenRequests() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthResourceParameterInAuthorizationAndToken()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth rejects authorization when AS metadata omits code_challenge_methods_supported",
            .httpClientTransportSetup
        )
        func testOAuthRejectsAuthorizationWithoutPKCEMetadata() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthRejectsAuthorizationWithoutPKCEMetadata()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth rejects authorization when AS metadata lacks PKCE S256 support",
            .httpClientTransportSetup
        )
        func testOAuthRejectsAuthorizationWithoutS256PKCE() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthRejectsAuthorizationWithoutS256PKCE()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth rejects authorization response redirect URI mismatch",
            .httpClientTransportSetup
        )
        func testOAuthRejectsAuthorizationResponseRedirectMismatch() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthRejectsAuthorizationResponseRedirectMismatch()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth rejects authorization response state mismatch",
            .httpClientTransportSetup
        )
        func testOAuthRejectsAuthorizationResponseStateMismatch() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthRejectsAuthorizationResponseStateMismatch()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth sends access token only via Authorization header", .httpClientTransportSetup)
        func testOAuthDoesNotSendAccessTokenInBodyOrQuery() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthAccessTokenOnlyViaAuthorizationHeader()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth sends Bearer Authorization header on every request in a logical session", .httpClientTransportSetup)
        func testOAuthUsesAuthorizationHeaderForEveryRequestInSession() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthAuthorizationHeaderForEveryRequestInSession()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            try await transport.send(scenario.messageData)
            let receivedFirst = try await iterator.next()
            #expect(receivedFirst == scenario.expectedResponseData)

            try await transport.send(scenario.secondMessageData!)
            let receivedSecond = try await iterator.next()
            #expect(receivedSecond == scenario.secondExpectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth streaming GET requests use Authorization header and not query token", .httpClientTransportSetup)
        func testOAuthStreamingGETUsesAuthorizationHeaderOnly() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthStreamingGETUsesAuthorizationHeaderOnly()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                sessionIDWaitTimeout: scenario.sessionIDWaitTimeout!,
                protocolVersion: Version.latestHandshake,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await transport.disconnect()
        }

        @Test("OAuth rejects non-Bearer token_type for MCP resource requests", .httpClientTransportSetup)
        func testOAuthRejectsNonBearerTokenType() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthRejectsNonBearerTokenType()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(underlying as? OAuthAuthorizationError == .tokenResponseInvalid)
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth token endpoint failures redact raw response body", .httpClientTransportSetup)
        func testOAuthTokenEndpointFailureRedactsResponseBody() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthTokenEndpointFailureRedactsResponseBody()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth rejects non-HTTPS token endpoint from AS metadata", .httpClientTransportSetup)
        func testOAuthRejectsNonHTTPSTokenEndpoint() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthRejectsNonHTTPSTokenEndpoint()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth allows loopback http authorization server endpoints when explicitly enabled",
            .httpClientTransportSetup
        )
        func testOAuthAllowsLoopbackHTTPAuthorizationServerEndpointsWhenEnabled() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage.configureOAuthAllowsLoopbackHTTPAuthorizationServerEndpoints()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)
            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth accessTokenProvider receives SDK discovery context", .httpClientTransportSetup)
        func testOAuthAccessTokenProviderReceivesDiscoveryContext() async throws {
            let (scenario, providerTracker) = await MockURLProtocol.requestHandlerStorage
                .configureOAuthAccessTokenProviderReceivesDiscoveryContext()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            let capturedContext = await providerTracker.capturedContext
            #expect(capturedContext != nil)
            #expect(capturedContext?.statusCode == 401)
            #expect(capturedContext?.endpoint == scenario.testEndpoint)
            #expect(capturedContext?.resource == scenario.testEndpoint)
            #expect(capturedContext?.authorizationServer == URL(string: "https://localhost:8080/auth"))
            #expect(capturedContext?.tokenEndpoint == URL(string: "https://localhost:8080/oauth/token"))
            #expect(capturedContext?.challengedScopes == Set(["files:read", "files:write"]))
            #expect(Set(capturedContext?.scopesSupported ?? []) == Set(["files:read", "files:write"]))
            #expect(capturedContext?.requestedScopes == Set(["files:read", "files:write"]))

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth discovery uses resource_metadata URL from WWW-Authenticate when present", .httpClientTransportSetup)
        func testOAuthDiscoveryUsesHeaderResourceMetadataWhenPresent() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthDiscoveryUsesHeaderResourceMetadata()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth discovery falls back to well-known metadata URLs in required order", .httpClientTransportSetup)
        func testOAuthDiscoveryFallbackWellKnownOrder() async throws {
            let (scenario, tracker) = await MockURLProtocol.requestHandlerStorage
                .configureOAuthDiscoveryFallbackWellKnownOrder()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            let metadataRequests = await tracker.requests
            let fallbackPathMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-protected-resource/public/mcp")!
            let fallbackRootMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-protected-resource")!
            #expect(metadataRequests == [fallbackPathMetadataURL, fallbackRootMetadataURL])

            await transport.disconnect()
        }

        @Test("Without any metadata, OAuth falls back to the server root endpoints (2025-03-26)", .httpClientTransportSetup)
        func testOAuthDiscoveryFailsWhenMetadataUnavailable() async throws {
            let (scenario, tracker) = await MockURLProtocol.requestHandlerStorage
                .configureOAuthDiscoveryFailsWhenMetadataUnavailable()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to fail when PRM discovery fails")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            let requests = await tracker.requests
            let fallbackPathMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-protected-resource/public/mcp")!
            let fallbackRootMetadataURL = URL(
                string: "https://localhost:8080/.well-known/oauth-protected-resource")!
            #expect(Array(requests.prefix(2)) == [fallbackPathMetadataURL, fallbackRootMetadataURL])
            // No metadata anywhere: registration goes to the server root.
            #expect(requests.last == URL(string: "https://localhost:8080/register")!)

            await transport.disconnect()
        }

        @Test("OAuth authorization server metadata discovery tries path issuer URLs in RFC order", .httpClientTransportSetup)
        func testOAuthAuthorizationServerMetadataDiscoveryOrderForPathIssuer() async throws {
            let (scenario, tracker) = await MockURLProtocol.requestHandlerStorage
                .configureOAuthASMetadataDiscoveryOrderForPathIssuer()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            let requests = await tracker.requests
            let asMetadataOAuthInsertedURL = URL(
                string: "https://localhost:8080/.well-known/oauth-authorization-server/tenant1")!
            let asMetadataOIDCInsertedURL = URL(
                string: "https://localhost:8080/.well-known/openid-configuration/tenant1")!
            let asMetadataOIDCAppendedURL = URL(
                string: "https://localhost:8080/tenant1/.well-known/openid-configuration")!
            #expect(requests == [asMetadataOAuthInsertedURL, asMetadataOIDCInsertedURL, asMetadataOIDCAppendedURL])

            await transport.disconnect()
        }

        @Test("OAuth authorization server metadata discovery tries root issuer URLs in RFC order", .httpClientTransportSetup)
        func testOAuthAuthorizationServerMetadataDiscoveryOrderForRootIssuer() async throws {
            let (scenario, tracker) = await MockURLProtocol.requestHandlerStorage
                .configureOAuthASMetadataDiscoveryOrderForRootIssuer()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            let requests = await tracker.requests
            let asMetadataOAuthURL = URL(
                string: "https://localhost:8080/.well-known/oauth-authorization-server")!
            let asMetadataOIDCURL = URL(
                string: "https://localhost:8080/.well-known/openid-configuration")!
            #expect(requests == [asMetadataOAuthURL, asMetadataOIDCURL])

            await transport.disconnect()
        }

        @Test("OAuth registration prefers CIMD when AS advertises support", .httpClientTransportSetup)
        func testOAuthRegistrationPrefersCIMDWhenAdvertised() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthRegistrationPrefersCIMDWhenAdvertised()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth pre-registration uses static client credentials without dynamic registration", .httpClientTransportSetup)
        func testOAuthPreRegistrationUsesStaticCredentialsWithoutDynamicRegistration() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthPreRegistrationUsesStaticCredentials()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth registration falls back to dynamic registration when CIMD is not advertised", .httpClientTransportSetup)
        func testOAuthRegistrationFallsBackToDynamicRegistrationWhenCIMDNotAdvertised() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthRegistrationFallsBackToDynamicRegistrationCIMDNotAdvertised()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth registration falls back to dynamic registration when CIMD capability is absent", .httpClientTransportSetup)
        func testOAuthRegistrationFallsBackToDynamicRegistrationWhenCIMDCapabilityMissing() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthRegistrationFallsBackToDynamicRegistrationCIMDCapabilityMissing()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth registration surfaces actionable error when no supported mechanism is available", .httpClientTransportSetup)
        func testOAuthRegistrationMissingMechanismReturnsActionableError() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthRegistrationMissingMechanismReturnsActionableError()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth CIMD rejects non-HTTPS client_id URL when AS advertises support", .httpClientTransportSetup)
        func testOAuthCIMDRejectsNonHTTPSClientIDURL() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthCIMDRejectsNonHTTPSClientIDURL()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth rejects insecure MCP endpoint URL", .httpClientTransportSetup)
        func testOAuthRejectsInsecureMCPEndpointURL() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthRejectsInsecureMCPEndpointURL()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth rejects non-loopback http redirect URI", .httpClientTransportSetup)
        func testOAuthRejectsNonLoopbackHTTPRedirectURI() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthRejectsNonLoopbackHTTPRedirectURI()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            do {
                try await transport.send(scenario.messageData)
                Issue.record("Expected send to throw an error")
            } catch let error as MCPError {
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected MCPError.transportError, got \(error)")
                    throw error
                }
                let detail: String? = underlying.localizedDescription
                #expect(detail?.contains(scenario.expectedErrorSubstring!) == true)
                for unexpected in scenario.unexpectedErrorSubstrings {
                    #expect(detail?.contains(unexpected) == false)
                }
            } catch {
                Issue.record("Expected MCPError, got \(error)")
                throw error
            }

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("OAuth PRM cache is invalidated when resource_metadata URL changes between challenges", .httpClientTransportSetup)
        func testOAuthPRMCacheInvalidatedOnResourceMetadataURLChange() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthPRMCacheInvalidatedOnResourceMetadataURLChange()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            try await transport.send(scenario.messageData)
            let receivedFirst = try await iterator.next()
            #expect(receivedFirst == scenario.expectedResponseData)

            try await transport.send(scenario.secondMessageData!)
            let receivedSecond = try await iterator.next()
            #expect(receivedSecond == scenario.secondExpectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth token request uses PRM resource field as resource indicator",
            .httpClientTransportSetup)
        func testOAuthResourceUsesPRMResourceField() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthResourceUsesPRMResourceField()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth tries second authorization server when first returns no metadata",
            .httpClientTransportSetup)
        func testOAuthSecondAuthorizationServerTriedWhenFirstFails() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthSecondAuthorizationServerTriedWhenFirstFails()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth re-registers client after client_secret_expires_at has passed",
            .httpClientTransportSetup)
        func testOAuthReRegistersAfterClientSecretExpiry() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthReRegistersAfterClientSecretExpiry()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            try await transport.send(scenario.messageData)
            let receivedFirst = try await iterator.next()
            #expect(receivedFirst == scenario.expectedResponseData)

            try await transport.send(scenario.secondMessageData!)
            let receivedSecond = try await iterator.next()
            #expect(receivedSecond == scenario.secondExpectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth skips AS metadata with wrong issuer and uses next URL variant",
            .httpClientTransportSetup)
        func testOAuthIssuerMismatchTriesNextURLVariant() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthIssuerMismatchTriesNextURLVariant()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth proactively refreshes token when within proactive refresh window",
            .httpClientTransportSetup)
        func testOAuthProactiveTokenRefreshWithinWindow() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthProactiveTokenRefreshWithinWindow()

            let storage = InMemoryOAuthTokenStorage()
            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration, tokenStorage: storage),
                logger: nil
            )

            try await transport.connect()

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            try await transport.send(scenario.messageData)
            let receivedFirst = try await iterator.next()
            #expect(receivedFirst == scenario.expectedResponseData)

            // 200 s later the 300 s token is within its renewal window.
            let resource = try DefaultOAuthMetadataDiscovery().canonicalResourceURI(from: scenario.testEndpoint)
            let token = try #require(storage.load(for: resource))
            storage.save(
                OAuthAccessToken(
                    value: token.value, tokenType: token.tokenType, expiresAt: Date().addingTimeInterval(100),
                    scopes: token.scopes, authorizationServer: token.authorizationServer,
                    refreshToken: token.refreshToken, clientID: token.clientID),
                for: resource)

            try await transport.send(scenario.secondMessageData!)
            let receivedSecond = try await iterator.next()
            #expect(receivedSecond == scenario.secondExpectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth dynamic registration negotiates client_secret_basic and uses percent-encoded Basic header",
            .httpClientTransportSetup)
        func testOAuthDynamicRegistrationClientSecretBasic() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthDynamicRegistrationClientSecretBasic()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth dynamic registration negotiates client_secret_post and sends credentials in form body",
            .httpClientTransportSetup)
        func testOAuthDynamicRegistrationClientSecretPost() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthDynamicRegistrationClientSecretPost()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth re-registers cleanly when dynamically registered client_secret_basic expires",
            .httpClientTransportSetup)
        func testOAuthDynamicRegistrationSecretExpiryReRegisters() async throws {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthDynamicRegistrationSecretExpiryReRegisters()

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: false,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            try await transport.send(scenario.messageData)
            let receivedFirst = try await iterator.next()
            #expect(receivedFirst == scenario.expectedResponseData)

            try await transport.send(scenario.secondMessageData!)
            let receivedSecond = try await iterator.next()
            #expect(receivedSecond == scenario.secondExpectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test(
            "OAuth authorization_code dynamic registration negotiates secret-based auth method",
            .httpClientTransportSetup,
            arguments: ["client_secret_basic", "client_secret_post"]
        )
        func testOAuthAuthorizationCodeDynamicRegistrationSecretAuth(authMethod: String)
            async throws
        {
            let scenario = await MockURLProtocol.requestHandlerStorage
                .configureOAuthAuthorizationCodeDynamicRegistration(authMethod: authMethod)

            let transport = HTTPClientTransport(
                endpoint: scenario.testEndpoint,
                configuration: MockResponses.ephemeralConfiguration(),
                opensStandaloneStream: scenario.opensStandaloneStream,
                authorizer: OAuthAuthorizer(configuration: scenario.oauthConfiguration),
                logger: nil
            )

            try await transport.connect()
            try await transport.send(scenario.messageData)

            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            #expect(received == scenario.expectedResponseData)

            await MockURLProtocol.verifyCallCounts(scenario.expectedCallCounts)
            await transport.disconnect()
        }

        @Test("Send With Protocol Version Header", .httpClientTransportSetup)
        func testProtocolVersionHeader() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]

            let protocolVersion = "2025-11-25"
            let transport = HTTPClientTransport(
                endpoint: testEndpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                protocolVersion: protocolVersion,
                logger: nil
            )
            try await transport.connect()

            let messageData = #"{"jsonrpc":"2.0","method":"test","id":6}"#.data(using: .utf8)!

            await MockURLProtocol.requestHandlerStorage.setHandler {
                [testEndpoint, protocolVersion] (request: URLRequest) in
                // Verify the protocol version header is present
                #expect(
                    request.value(forHTTPHeaderField: "MCP-Protocol-Version")
                        == protocolVersion)

                let response = HTTPURLResponse(
                    url: testEndpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (response, Data())
            }

            try await transport.send(messageData)
            await transport.disconnect()
        }

        // swift-corelibs-foundation traps when a URLProtocol reports a
        // redirect; there `HTTPClientTransportRedirectTests` covers it.
        #if !canImport(FoundationNetworking)
            @Test(
                "A redirected POST gets the authorizer's headers for its URL on the same origin, and no credentials on another",
                .httpClientTransportSetup,
                arguments: [("https://localhost:8080/moved", true), ("https://other.example.com/mcp", false)])
            func testRedirectedPostCredentials(target: String, sameOrigin: Bool) async throws {
                let messageData = Data(#"{"jsonrpc":"2.0","method":"tools/list","id":7}"#.utf8)
                let responseData = Data(#"{"jsonrpc":"2.0","result":{},"id":7}"#.utf8)
                let log = SentRequestLog()
                await MockURLProtocol.requestHandlerStorage.simulateRedirects()
                await MockURLProtocol.setHandler { [testEndpoint] request in
                    _ = await log.append(request)
                    let url = try #require(request.url)
                    if url == testEndpoint {
                        return (HTTPURLResponse(
                            url: url, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!, Data())
                    }
                    return (HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!, responseData)
                }
                let transport = redirectTestTransport(opensStandaloneStream: false)
                try await transport.connect()

                try await transport.send(messageData)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == responseData)

                let requests = await log.requests
                try #require(requests.count == 2)
                CredentialHeadersAuthorizer.expectCredentials(in: requests[0], for: testEndpoint, method: "POST")
                let targetURL = try #require(URL(string: target))
                #expect(requests[1].url == targetURL)
                #expect(requests[1].httpMethod == "POST")
                if sameOrigin {
                    CredentialHeadersAuthorizer.expectCredentials(in: requests[1], for: targetURL, method: "POST")
                } else {
                    CredentialHeadersAuthorizer.expectNoCredentials(in: requests[1])
                }
                await transport.disconnect()
            }

            @Test(
                "A redirected GET stream gets the authorizer's headers for its URL on the same origin, and no credentials on another",
                .httpClientTransportSetup,
                arguments: [("https://localhost:8080/events", true), ("https://other.example.com/events", false)])
            func testRedirectedGetCredentials(target: String, sameOrigin: Bool) async throws {
                let targetURL = try #require(URL(string: target))
                let event = Data(#"{"jsonrpc":"2.0","method":"notifications/message"}"#.utf8)
                let log = SentRequestLog()
                await MockURLProtocol.requestHandlerStorage.simulateRedirects()
                await MockURLProtocol.setHandler { [testEndpoint] request in
                    _ = await log.append(request)
                    let url = try #require(request.url)
                    switch (request.httpMethod, url) {
                    case ("POST", _):
                        return (HTTPURLResponse(
                            url: url, statusCode: 202, httpVersion: "HTTP/1.1",
                            headerFields: ["Mcp-Session-Id": "session-1"])!, Data())
                    case ("GET", testEndpoint):
                        return (HTTPURLResponse(
                            url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                            headerFields: ["Location": target])!, Data())
                    default:
                        return (HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"])!,
                            Data("id: e1\ndata: ".utf8) + event + Data("\n\n".utf8))
                    }
                }
                let transport = redirectTestTransport(opensStandaloneStream: true)
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == event)

                let gets = await log.requests.filter { $0.httpMethod == "GET" }
                try #require(gets.count >= 2)
                CredentialHeadersAuthorizer.expectCredentials(in: gets[0], for: testEndpoint, method: "GET")
                #expect(gets[1].url == targetURL)
                if sameOrigin {
                    CredentialHeadersAuthorizer.expectCredentials(in: gets[1], for: targetURL, method: "GET")
                } else {
                    CredentialHeadersAuthorizer.expectNoCredentials(in: gets[1])
                }
                #expect(gets[1].value(forHTTPHeaderField: "Mcp-Session-Id") == (sameOrigin ? "session-1" : nil))
                #expect(gets[1].value(forHTTPHeaderField: "Accept") == "text/event-stream")
                await transport.disconnect()
            }

            @Test(
                "Cross-origin redirect reply to notifications/initialized does not wake standalone GET",
                .httpClientTransportSetup)
            func testCrossOriginRedirectOnInitializedDoesNotWakeStandaloneGET() async throws {
                let foreignEndpoint = URL(string: "https://other.example.com/mcp")!
                let foreignReached = Mutex(false)
                let gets = Mutex(0)
                await MockURLProtocol.requestHandlerStorage.simulateRedirects()
                await MockURLProtocol.setHandler { request in
                    let url = try #require(request.url)
                    if request.httpMethod == "GET" {
                        gets.withLock { $0 += 1 }
                        return (HTTPURLResponse(
                            url: url, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
                    }
                    if url == foreignEndpoint {
                        foreignReached.withLock { $0 = true }
                        return (HTTPURLResponse(
                            url: url, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
                    }
                    let body = request.readBody() ?? Data()
                    let text = String(decoding: body, as: UTF8.self)
                    if text.contains("notifications/initialized") {
                        return (HTTPURLResponse(
                            url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                            headerFields: ["Location": foreignEndpoint.absoluteString])!, Data())
                    }
                    let reply = Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#.utf8)
                    return (HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "application/json",
                            HTTPHeaderName.sessionID: "origin-session",
                        ])!, reply)
                }

                let log = CapturingLogHandler(minimumLevel: .debug)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [MockURLProtocol.self]
                let transport = HTTPClientTransport(
                    endpoint: testEndpoint,
                    configuration: configuration,
                    opensStandaloneStream: true,
                    sessionIDWaitTimeout: .seconds(60),
                    logger: Logger(label: "mcp.test.redirect-initialized-mock") { _ in log })
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Starting SSE retry loop") } })
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                #expect(foreignReached.withLock { $0 })
                #expect(
                    log.messages.contains(
                        "Ignoring notifications/initialized on a response redirected across origins"))
                #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(gets.withLock { $0 } == 0)
                await transport.disconnect()
            }

            /// A transport with a ``CredentialHeadersAuthorizer`` and its
            /// `requestModifier`.
            private func redirectTestTransport(opensStandaloneStream: Bool) -> HTTPClientTransport {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [MockURLProtocol.self]
                return HTTPClientTransport(
                    endpoint: testEndpoint, configuration: configuration, opensStandaloneStream: opensStandaloneStream,
                    sessionIDWaitTimeout: .seconds(1), protocolVersion: Version.latestHandshake, authorizer: CredentialHeadersAuthorizer(),
                    requestModifier: CredentialHeadersAuthorizer.modify)
            }
        #endif
    }

    /// Adds `Authorization` and a `DPoP` "proof" that names the method and
    /// URL it was made for; its `modify` adds `Proxy-Authorization`, `Cookie`
    /// and `X-Custom`, as a `requestModifier`. It throws for a URL whose path
    /// is `failingPath`.
    struct CredentialHeadersAuthorizer: HTTPClientAuthorizer {
        static let authorization = "DPoP access-token"
        static let proxyAuthorization = "Basic cHJveHk6cHc="
        static let cookie = "sid=modifier"

        static let modify: @Sendable (inout URLRequest) async throws -> Void = { request in
            request.setValue(proxyAuthorization, forHTTPHeaderField: "Proxy-Authorization")
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            request.setValue("kept", forHTTPHeaderField: "X-Custom")
        }

        static func proof(for method: String, _ url: URL) -> String { "proof for \(method) \(url.absoluteString)" }

        let maximumAuthorizationAttempts = 1
        var failingPath: String?

        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            if url.path == failingPath { throw URLError(.userAuthenticationRequired) }
            return ["Authorization": Self.authorization, "DPoP": Self.proof(for: method, url)]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            .unhandled
        }

        /// Expects the headers made for `url` and `method` on `request`, and `X-Custom`.
        static func expectCredentials(
            in request: URLRequest, for url: URL, method: String, sourceLocation: SourceLocation = #_sourceLocation
        ) {
            expect(
                [
                    "authorization": authorization, "dpop": proof(for: method, url),
                    "proxy-authorization": proxyAuthorization, "cookie": cookie,
                ], in: request.allHTTPHeaderFields ?? [:], sourceLocation: sourceLocation)
        }

        /// Expects none of the credentials on `request`, and `X-Custom`.
        static func expectNoCredentials(in request: URLRequest, sourceLocation: SourceLocation = #_sourceLocation) {
            expect(
                ["authorization": nil, "dpop": nil, "proxy-authorization": nil, "cookie": nil],
                in: request.allHTTPHeaderFields ?? [:], sourceLocation: sourceLocation)
        }

        /// Expects `credentials` (`nil`: absent) and `X-Custom` in `headers`,
        /// whose names are in any case.
        static func expect(
            _ credentials: [String: String?], in headers: [String: String], sourceLocation: SourceLocation
        ) {
            let headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
            for (name, value) in credentials {
                #expect(headers[name] == value, "\(name)", sourceLocation: sourceLocation)
            }
            #expect(headers["x-custom"] == "kept", sourceLocation: sourceLocation)
        }
    }

    // LoopbackHTTPServer uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        // A real URLSession on loopback servers: on swift-corelibs-foundation a
        // URLProtocol can't report a redirect. The servers have no TLS, so a
        // redirect from https to http is covered by the unit tests of
        // HTTPRedirect in OAuthURLValidatorTests.
        @Suite("HTTP client transport redirects", .serialized, .timeLimit(.minutes(2)))
        struct HTTPClientTransportRedirectTests {
            let message = Data(#"{"jsonrpc":"2.0","method":"tools/list","id":7}"#.utf8)
            let response = Data(#"{"jsonrpc":"2.0","result":{},"id":7}"#.utf8)

            /// The first of `logs` that contains `text`, or `nil` when none does
            /// within `timeout`.
            static func firstLog(
                containing text: String, in logs: AsyncStream<String>, within timeout: Duration = .seconds(30)
            ) async -> String? {
                await withTaskGroup(of: String?.self) { group in
                    group.addTask {
                        for await message in logs where message.contains(text) { return message }
                        return nil
                    }
                    group.addTask {
                        try? await Task.sleep(for: timeout)
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
            }

            @Test("A redirect to a scheme other than http and https is not followed")
            func redirectToOtherScheme() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = ["/mcp": (307, ["Location": "ftp://127.0.0.1:\(server.port)/x"], Data())]
                let log = CapturingLogHandler()
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: CredentialHeadersAuthorizer(),
                    logger: Logger(label: "mcp.test.redirect-scheme") { _ in log })
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                // As for any redirect that is not followed, the 3xx is the answer.
                #expect((underlying as? HTTPStatusError)?.statusCode == 307, "\(underlying)")
                #expect(server.requested == ["/mcp"])
                #expect(log.messages.contains("Redirect not followed: its target is not an http or https URL"))
                await transport.disconnect()
            }

            // The refused hop is never requested, so it needs no listener off the
            // machine: `.invalid` never resolves (RFC 6761 §6.4), and a hop the
            // transport did follow would fail to connect instead of answering 307.
            @Test("A redirect from a loopback host to http on another host is not followed")
            func redirectOffLoopbackIsNotFollowed() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = ["/mcp": (307, ["Location": "http://mcp.invalid/x"], Data())]
                let log = CapturingLogHandler()
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    logger: Logger(label: "mcp.test.redirect-off-loopback") { _ in log })
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                #expect((underlying as? HTTPStatusError)?.statusCode == 307, "\(underlying)")
                #expect(server.requested == ["/mcp"])
                #expect(log.messages.contains(
                    "Redirect not followed: it goes from a loopback host to http on a host that is not a loopback host"))
                await transport.disconnect()
            }

            @Test("A redirect from loopback http to loopback http on another port is followed, with its body")
            func redirectToOtherLoopbackPort() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                server.routes = ["/mcp": (307, ["Location": "\(other.baseURL)/landed"], Data())]
                other.routes = ["/landed": (200, ["Content-Type": "application/json"], response)]
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false)
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)
                #expect(other.requests.map(\.path) == ["/landed"])
                #expect(other.requests.first?.body == message)
                await transport.disconnect()
            }

            @Test(
                "A 301, 302 or 303 makes a POST a GET without a body, and a 308 keeps both, with a proof for the hop's method",
                arguments: [(301, "GET"), (302, "GET"), (303, "GET"), (308, "POST")])
            func methodOfRedirect(status: Int, method: String) async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (status, ["Location": "/landed"], Data()),
                    "/landed": (200, ["Content-Type": "application/json"], response),
                ]
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: CredentialHeadersAuthorizer(), requestModifier: CredentialHeadersAuthorizer.modify)
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                #expect(server.requested == ["/mcp", "/landed"])
                let landed = try #require(server.requests.last)
                #expect(landed.method == method)
                #expect(landed.body == (method == "POST" ? message : Data()))
                CredentialHeadersAuthorizer.expect(
                    [
                        "authorization": CredentialHeadersAuthorizer.authorization,
                        "dpop": CredentialHeadersAuthorizer.proof(for: method, URL(string: "\(server.baseURL)/landed")!),
                    ], in: landed.headers, sourceLocation: #_sourceLocation)
                await transport.disconnect()
            }

            @Test("A same-origin hop for which the authorizer has no headers carries none, and its 401 is a challenge for the endpoint")
            func sameOriginHopWithoutHeaders() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (401, ["WWW-Authenticate": "DPoP"], Data()),
                ]
                let authorizer = RecordingRedirectAuthorizer()
                let endpoint = URL(string: "\(server.baseURL)/mcp")!
                let transport = HTTPClientTransport(
                    endpoint: endpoint, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: authorizer, requestModifier: CredentialHeadersAuthorizer.modify)
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                #expect((underlying as? HTTPStatusError)?.statusCode == 401, "\(underlying)")
                // Not protectedResourceMismatch: the authorizer handles it, for the endpoint.
                let challenge = try #require(authorizer.challenges.first)
                #expect(authorizer.challenges.count == 1)
                #expect(challenge.statusCode == 401)
                #expect(challenge.endpoint == endpoint)
                // The redirected hop carried no Authorization, not the first request's token.
                #expect(challenge.sentAuthorization == nil)
                let landed = try #require(server.requests.last)
                #expect(landed.path == "/landed")
                CredentialHeadersAuthorizer.expect(
                    [
                        "authorization": nil, "dpop": nil,
                        "proxy-authorization": CredentialHeadersAuthorizer.proxyAuthorization,
                        "cookie": CredentialHeadersAuthorizer.cookie,
                    ], in: landed.headers, sourceLocation: #_sourceLocation)
                await transport.disconnect()
            }

            @Test("A 401 after a same-origin redirect reports the final hop's Authorization header")
            func redirectedChallengeReportsFinalHopAuthorization() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (401, ["WWW-Authenticate": "Bearer"], Data()),
                ]
                let authorizer = RecordingRedirectAuthorizer(landedHeaders: ["Authorization": "Bearer rotated"])
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: authorizer)
                try await transport.connect()

                _ = await #expect(throws: MCPError.self) { try await transport.send(message) }
                let challenge = try #require(authorizer.challenges.first)
                #expect(challenge.sentAuthorization == "Bearer rotated")
                await transport.disconnect()
            }

            @Test("A same-origin redirect to a URL with a fragment fails with a single transportError wrapping invalidResourceURI")
            func redirectToFragmentSingleWrapped() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed#frag"], Data()),
                    "/landed": (200, ["Content-Type": "application/json"], response),
                ]
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: CredentialHeadersAuthorizer())
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                let oauthError = try #require(underlying as? OAuthAuthorizationError)
                #expect(oauthError.code == .invalidResourceURI)
                #expect(server.requested == ["/mcp"])
                await transport.disconnect()
            }

            @Test("A stateful session's Mcp-Session-Id follows a redirect to the same origin only", arguments: [false, true])
            func sessionIDRedirect(crossOrigin: Bool) async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let landing = crossOrigin ? other : server
                let calls = Mutex(0)
                server.respond = { request in
                    let n = calls.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if n == 1 {
                        return (
                            200,
                            ["Content-Type": "application/json", "Mcp-Session-Id": "sess-123"],
                            Data(#"{"jsonrpc":"2.0","result":{},"id":7}"#.utf8)
                        )
                    }
                    if request.path == "/mcp" {
                        return (307, ["Location": "\(landing.baseURL)/landed"], Data())
                    }
                    return nil
                }
                landing.routes["/landed"] = (200, ["Content-Type": "application/json"], response)
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false)
                try await transport.connect()

                // First request establishes the session ID.
                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)
                // Second request redirects with Mcp-Session-Id set.
                try await transport.send(message)
                #expect(try await iterator.next() == response)

                #expect(server.requests[1].headers["mcp-session-id"] == "sess-123")
                let landed = try #require(landing.requests.first { $0.path == "/landed" })
                #expect(landed.headers["mcp-session-id"] == (crossOrigin ? nil : "sess-123"))
                await transport.disconnect()
            }

            @Test("A 404 from a cross-origin redirect hop without Mcp-Session-Id does not expire the session")
            func crossOriginRedirect404DoesNotExpireSession() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let calls = Mutex(0)
                server.respond = { request in
                    let n = calls.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if n == 1 {
                        return (
                            200,
                            ["Content-Type": "application/json", "Mcp-Session-Id": "sess-live"],
                            Data(#"{"jsonrpc":"2.0","result":{},"id":7}"#.utf8)
                        )
                    }
                    if n == 2 {
                        return (307, ["Location": "\(other.baseURL)/missing"], Data())
                    }
                    return (200, ["Content-Type": "application/json"], Data(#"{"jsonrpc":"2.0","result":{},"id":7}"#.utf8))
                }
                other.routes["/missing"] = (404, [:], Data())
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false)
                try await transport.connect()

                // Establish the session.
                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)
                #expect(await transport.sessionID == "sess-live")

                // Redirect cross-origin to a 404: Mcp-Session-Id was stripped, so the session stays alive.
                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                let statusError = try #require(underlying as? HTTPStatusError)
                #expect(statusError.statusCode == 404)
                #expect(!statusError.isSessionExpired)
                #expect(other.requests.first?.headers["mcp-session-id"] == nil)
                #expect(await transport.sessionID == "sess-live")

                // A follow-up request on the original endpoint still sends the live session ID.
                try await transport.send(message)
                #expect(try await iterator.next() == response)
                #expect(server.requests.last?.headers["mcp-session-id"] == "sess-live")
                await transport.disconnect()
            }

            @Test("A cross-origin 2xx redirect response cannot overwrite or initialize Mcp-Session-Id on POST")
            func crossOriginRedirectPostIgnoresForeignSessionID() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }

                // Case 1: existing live session is not overwritten by a foreign origin.
                do {
                    let calls = Locked(0)
                    server.respond = { _ in
                        let n = calls.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        if n == 1 {
                            return (200, ["Content-Type": "application/json", "Mcp-Session-Id": "sess-live"], response)
                        }
                        if n == 2 {
                            return (307, ["Location": "\(other.baseURL)/foreign"], Data())
                        }
                        return (200, ["Content-Type": "application/json"], response)
                    }
                    other.routes["/foreign"] = (
                        200, ["Content-Type": "application/json", "Mcp-Session-Id": "sess-foreign"], response
                    )
                    let transport = HTTPClientTransport(
                        endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false)
                    try await transport.connect()
                    var iterator = await transport.receive().makeAsyncIterator()

                    try await transport.send(message)
                    #expect(try await iterator.next() == response)
                    #expect(await transport.sessionID == "sess-live")

                    try await transport.send(message)
                    #expect(try await iterator.next() == response)
                    #expect(await transport.sessionID == "sess-live")

                    try await transport.send(message)
                    #expect(try await iterator.next() == response)
                    #expect(server.requests.last?.headers["mcp-session-id"] == "sess-live")
                    await transport.disconnect()
                }

                // Case 2: unset sessionID stays nil when a cross-origin redirect returns Mcp-Session-Id.
                do {
                    server.respond = nil
                    server.routes = ["/mcp": (307, ["Location": "\(other.baseURL)/foreign"], Data())]
                    other.routes["/foreign"] = (
                        200, ["Content-Type": "application/json", "Mcp-Session-Id": "sess-foreign"], response
                    )
                    let transport = HTTPClientTransport(
                        endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false)
                    try await transport.connect()
                    var iterator = await transport.receive().makeAsyncIterator()

                    try await transport.send(message)
                    #expect(try await iterator.next() == response)
                    #expect(await transport.sessionID == nil)
                    await transport.disconnect()
                }
            }

            @Test("A cross-origin 2xx redirect response cannot overwrite Mcp-Session-Id on the GET stream")
            func crossOriginRedirectGetStreamIgnoresForeignSessionID() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/ping"}"#.utf8)
                let sseBody = Data("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/ping\"}\n\n".utf8)
                server.respond = { request in
                    if request.method == "POST" {
                        return (200, ["Content-Type": "application/json", "Mcp-Session-Id": "sess-live"], response)
                    }
                    return (307, ["Location": "\(other.baseURL)/events"], Data())
                }
                other.routes["/events"] = (
                    200, ["Content-Type": "text/event-stream", "Mcp-Session-Id": "sess-foreign-get"], sseBody
                )
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: true,
                    protocolVersion: Version.latestHandshake)
                try await transport.connect()
                var iterator = await transport.receive().makeAsyncIterator()

                // POST establishes sess-live, triggering the standalone GET stream which redirects to other.
                try await transport.send(message)
                var received: [Data] = []
                while received.count < 2, let next = try await iterator.next() {
                    received.append(next)
                }
                #expect(received.contains(response))
                #expect(received.contains(notification))
                #expect(other.requests.first?.path == "/events")
                #expect(other.requests.first?.headers["mcp-session-id"] == nil)
                #expect(await transport.sessionID == "sess-live")
                await transport.disconnect()
            }

            @Test("The authorizer sees a redirected request's response for the URL that answered it")
            func responseURLAfterRedirect() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (200, ["Content-Type": "application/json", "DPoP-Nonce": "n1"], response),
                ]
                let authorizer = RecordingRedirectAuthorizer()
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: authorizer)
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                // A DPoP nonce is recorded for the origin of that URL (RFC 9449 §8).
                #expect(authorizer.responses.map(\.url) == [URL(string: "\(server.baseURL)/landed")!])
                #expect(authorizer.responses.first?.nonce == "n1")
                await transport.disconnect()
            }

            // Cookies of the configuration's cookie storage are not request
            // headers: URLSession adds those of each hop's URL. Cookies ignore
            // the port (RFC 6265 §8.5), so another port on the host gets them,
            // and not the Cookie header of the request.
            @Test(
                "A cookie a redirect sets goes to the next hop from the cookie storage; a request's Cookie doesn't cross origins",
                arguments: [false, true])
            func cookieStorageAcrossRedirect(crossOrigin: Bool) async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let landing = crossOrigin ? other : server
                server.routes = [
                    "/mcp": (307, ["Location": "\(landing.baseURL)/landed", "Set-Cookie": "stored=1; Path=/"], Data())
                ]
                landing.routes["/landed"] = (200, ["Content-Type": "application/json"], response)
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    requestModifier: { request in
                        // The platforms differ on a request's Cookie next to stored ones on one origin.
                        if crossOrigin { request.setValue("app=1", forHTTPHeaderField: "Cookie") }
                    })
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                let landed = try #require(landing.requests.first { $0.path == "/landed" })
                #expect(landed.headers["cookie"] == "stored=1")
                await transport.disconnect()
            }

            @Test("A 307 to the same origin keeps the method and body, with the authorizer's headers for its URL")
            func sameOriginRedirect() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (200, ["Content-Type": "application/json"], response),
                ]
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: CredentialHeadersAuthorizer(), requestModifier: CredentialHeadersAuthorizer.modify)
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                #expect(server.requested == ["/mcp", "/landed"])
                let landed = try #require(server.requests.last)
                CredentialHeadersAuthorizer.expect(
                    [
                        "authorization": CredentialHeadersAuthorizer.authorization,
                        "dpop": CredentialHeadersAuthorizer.proof(for: "POST", URL(string: "\(server.baseURL)/landed")!),
                        "proxy-authorization": CredentialHeadersAuthorizer.proxyAuthorization,
                        "cookie": CredentialHeadersAuthorizer.cookie,
                    ], in: landed.headers, sourceLocation: #_sourceLocation)
                #expect(landed.body == message)
                await transport.disconnect()
            }

            @Test("A 401 from another origin that a redirect led to fails at once, naming the redirect target")
            func crossOriginChallengeFailsFast() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let target = "\(other.baseURL)/landed?sig=q-secret"
                // The endpoint asks for a token, then redirects the request that has one.
                server.respond = { request in
                    request.headers["authorization"] == nil
                        ? (401, ["WWW-Authenticate": "Bearer"], Data()) : (307, ["Location": target], Data())
                }
                other.respond = { _ in (401, ["WWW-Authenticate": "Bearer"], Data()) }
                let tokens = RecordingTokenClient()
                let authorizer = OAuthAuthorizer(
                    configuration: .clientCredentials(
                        authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")),
                    urlValidator: MockURLValidator(), discoveryClient: MockDiscoveryClient(), tokenEndpointClient: tokens,
                    clientRegistrar: MockClientRegistrar(), authCodeFlow: MockAuthCodeFlow())
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: authorizer)
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                let oauthError = try #require(underlying as? OAuthAuthorizationError)
                #expect(oauthError.code == .protectedResourceMismatch)
                #expect(oauthError.actual == ["\(other.baseURL)/landed"])
                let description = oauthError.errorDescription ?? ""
                #expect(description.contains("configure \(other.baseURL)/landed as the endpoint"), "\(description)")
                #expect(!description.contains("q-secret"), "\(description)")
                // One token, for the first 401; the second came from the other origin.
                #expect(tokens.calls.count == 1)
                #expect(server.requests.map { $0.headers["authorization"] } == [nil, "Bearer token-1"])
                #expect(other.requests.count == 1)
                #expect(other.requests.first?.headers["authorization"] == nil)
                await transport.disconnect()
            }

            @Test("A 401 after a hop through another origin and back fails at once, without credentials on the way back")
            func challengeAfterReturnFailsFast() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let back = "\(server.baseURL)/back"
                // The endpoint asks for a token, then redirects the request that has
                // one away; the other origin sends it back, where it moves on to a
                // URL that asks again.
                server.respond = { request in
                    switch (request.path, request.headers["authorization"]) {
                    case ("/mcp", nil): (401, ["WWW-Authenticate": "Bearer"], Data())
                    case ("/mcp", _): (307, ["Location": "\(other.baseURL)/hop"], Data())
                    case ("/back", _): (307, ["Location": "/landed"], Data())
                    default: (401, ["WWW-Authenticate": "Bearer"], Data())
                    }
                }
                other.respond = { _ in (307, ["Location": back], Data()) }
                let tokens = RecordingTokenClient()
                let authorizer = OAuthAuthorizer(
                    configuration: .clientCredentials(
                        authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")),
                    urlValidator: MockURLValidator(), discoveryClient: MockDiscoveryClient(), tokenEndpointClient: tokens,
                    clientRegistrar: MockClientRegistrar(), authCodeFlow: MockAuthCodeFlow())
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: authorizer, requestModifier: CredentialHeadersAuthorizer.modify)
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                let oauthError = try #require(underlying as? OAuthAuthorizationError)
                #expect(oauthError.code == .protectedResourceMismatch)
                #expect(oauthError.actual == ["\(other.baseURL)/hop"])
                let description = oauthError.errorDescription ?? ""
                #expect(
                    description.contains("and from there to \(server.baseURL)/landed, which it reached without credentials"),
                    "\(description)")
                // One token, for the first 401; the hops after the other origin had no credentials.
                #expect(tokens.calls.count == 1)
                #expect(server.requested == ["/mcp", "/mcp", "/back", "/landed"])
                #expect(other.requested == ["/hop"])
                for hop in [other.requests[0], server.requests[2], server.requests[3]] {
                    CredentialHeadersAuthorizer.expect(
                        ["authorization": nil, "dpop": nil, "proxy-authorization": nil, "cookie": nil],
                        in: hop.headers, sourceLocation: #_sourceLocation)
                }
                await transport.disconnect()
            }

            @Test("A same-origin redirect whose headers the authorizer can't make fails with the authorizer's error")
            func redirectWithoutHeadersIsNotFollowed() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (200, ["Content-Type": "application/json"], response),
                ]
                let log = CapturingLogHandler()
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: CredentialHeadersAuthorizer(failingPath: "/landed"),
                    logger: Logger(label: "mcp.test.redirect-failure") { _ in log })
                try await transport.connect()

                let error = await #expect(throws: MCPError.self) { try await transport.send(message) }
                guard case .transportError(let underlying) = error else {
                    Issue.record("Expected transportError, got \(String(describing: error))")
                    return
                }
                // The authorizer's error, not the 307 it left unanswered.
                #expect((underlying as? URLError)?.code == .userAuthenticationRequired, "\(underlying)")
                #expect(server.requested == ["/mcp"])
                #expect(log.messages.contains("Redirect not followed: no authorization headers for its target"))
                await transport.disconnect()
            }

            @Test("A 401 from another origin that a redirect led the GET stream to is not passed to the authorizer")
            func crossOriginChallengeOfGETStreamFailsFast() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                server.respond = { _ in (307, ["Location": "\(other.baseURL)/landed"], Data()) }
                other.respond = { _ in (401, ["WWW-Authenticate": "Bearer"], Data()) }
                let tokens = RecordingTokenClient()
                let authorizer = OAuthAuthorizer(
                    configuration: .clientCredentials(
                        authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")),
                    urlValidator: MockURLValidator(), discoveryClient: MockDiscoveryClient(), tokenEndpointClient: tokens,
                    clientRegistrar: MockClientRegistrar(), authCodeFlow: MockAuthCodeFlow())
                let (logs, sink) = AsyncStream<String>.makeStream()
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: true,
                    sessionIDWaitTimeout: .milliseconds(50), protocolVersion: Version.latestHandshake, authorizer: authorizer,
                    logger: Logger(label: "mcp.test.get-redirect") { _ in StreamingLogHandler(sink: sink) })
                try await transport.connect()

                // The GET stream logs its failure and tries again later.
                let failure = await Self.firstLog(containing: "SSE connection error", in: logs)
                await transport.disconnect()
                let message = try #require(failure)
                #expect(message.contains("configure \(other.baseURL)/landed as the endpoint"), "\(message)")
                #expect(tokens.calls.isEmpty)
                #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil })
            }

            @Test("A redirect loop ends after 20 redirects", .timeLimit(.minutes(1)))
            func redirectLimit() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.respond = { request in
                    let hop = Int(request.path.split(separator: "/").last ?? "") ?? 0
                    return (307, ["Location": "/hop/\(hop + 1)"], Data())
                }
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/hop/0")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: CredentialHeadersAuthorizer())
                try await transport.connect()

                // A URLError of the session is thrown as is.
                let error = await #expect(throws: URLError.self) { try await transport.send(message) }
                #expect(error?.code == .httpTooManyRedirects)
                // The first request and 20 redirects, as on every platform.
                #expect(server.requested == (0...20).map { "/hop/\($0)" })
                await transport.disconnect()
            }

            @Test("Cancelling a request while the authorizer makes a redirect's headers cancels that call", .timeLimit(.minutes(1)))
            func cancelDuringRedirectDecision() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (200, ["Content-Type": "application/json"], response),
                ]
                let authorizer = RedirectWaitingAuthorizer()
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    authorizer: authorizer)
                try await transport.connect()

                let sending = Task { try await transport.send(message) }
                for await _ in authorizer.entered { break }
                sending.cancel()
                // The call for the redirect sees the cancellation, and the request fails.
                for await _ in authorizer.cancelled { break }
                await #expect(throws: (any Error).self) { try await sending.value }
                #expect(server.requested == ["/mcp"])
                await transport.disconnect()
            }

            @Test(
                "An Authorization of the configuration follows a redirect to the same origin only",
                arguments: [false, true])
            func configurationCredentials(crossOrigin: Bool) async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let landing = crossOrigin ? other : server
                server.routes = ["/mcp": (307, ["Location": "\(landing.baseURL)/landed"], Data())]
                landing.routes["/landed"] = (200, ["Content-Type": "application/json"], response)
                let configuration = URLSessionConfiguration.ephemeral
                // Names in any case.
                configuration.httpAdditionalHeaders = [
                    "authorization": "Bearer config-token",
                    "PROXY-AUTHORIZATION": CredentialHeadersAuthorizer.proxyAuthorization, "cookie": "sid=config",
                    "mcp-session-id": "sess-config", "X-Config": "kept",
                ]
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: configuration, opensStandaloneStream: false)
                // The caller's configuration is not changed.
                #expect(configuration.httpAdditionalHeaders?["authorization"] as? String == "Bearer config-token")
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                let first = try #require(server.requests.first)
                #expect(first.headers["authorization"] == "Bearer config-token")
                #expect(first.headers["proxy-authorization"] == CredentialHeadersAuthorizer.proxyAuthorization)
                #expect(first.headers["cookie"] == "sid=config")
                #expect(first.headers["mcp-session-id"] == "sess-config")
                let landed = try #require(landing.requests.first { $0.path == "/landed" })
                #expect(landed.headers["authorization"] == (crossOrigin ? nil : "Bearer config-token"))
                #expect(landed.headers["cookie"] == (crossOrigin ? nil : "sid=config"))
                #expect(landed.headers["mcp-session-id"] == (crossOrigin ? nil : "sess-config"))
                #expect(
                    landed.headers["proxy-authorization"] == (crossOrigin ? nil : CredentialHeadersAuthorizer.proxyAuthorization))
                #expect(landed.headers["x-config"] == "kept")
                await transport.disconnect()
            }

            @Test("A request's Authorization wins over the configuration's, also after a redirect")
            func requestCredentialWinsOverConfiguration() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = [
                    "/mcp": (307, ["Location": "/landed"], Data()),
                    "/landed": (200, ["Content-Type": "application/json"], response),
                ]
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpAdditionalHeaders = ["Authorization": "Bearer config-token"]
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: configuration, opensStandaloneStream: false,
                    requestModifier: { request in
                        request.setValue("Bearer request-token", forHTTPHeaderField: "Authorization")
                    })
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                #expect(server.requested == ["/mcp", "/landed"])
                #expect(server.requests.map { $0.headers["authorization"] } == ["Bearer request-token", "Bearer request-token"])
                await transport.disconnect()
            }

            @Test(
                "Without an authorizer, a requestModifier's Authorization and Cookie follow a redirect to the same origin only",
                arguments: [false, true])
            func modifierCredentials(crossOrigin: Bool) async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let landing = crossOrigin ? other : server
                server.routes = ["/mcp": (307, ["Location": "\(landing.baseURL)/landed"], Data())]
                landing.routes["/landed"] = (200, ["Content-Type": "application/json"], response)
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!, configuration: .ephemeral, opensStandaloneStream: false,
                    requestModifier: { request in
                        request.setValue("Bearer user-token", forHTTPHeaderField: "Authorization")
                        request.setValue(CredentialHeadersAuthorizer.proxyAuthorization, forHTTPHeaderField: "Proxy-Authorization")
                        request.setValue("sid=user", forHTTPHeaderField: "Cookie")
                        request.setValue("a-proof", forHTTPHeaderField: "DPoP")
                        request.setValue("kept", forHTTPHeaderField: "X-Custom")
                    })
                try await transport.connect()

                try await transport.send(message)
                var iterator = await transport.receive().makeAsyncIterator()
                #expect(try await iterator.next() == response)

                let landed = try #require(landing.requests.first { $0.path == "/landed" })
                CredentialHeadersAuthorizer.expect(
                    [
                        "authorization": crossOrigin ? nil : "Bearer user-token",
                        "proxy-authorization": crossOrigin ? nil : CredentialHeadersAuthorizer.proxyAuthorization,
                        "cookie": crossOrigin ? nil : "sid=user",
                        "dpop": nil,
                    ], in: landed.headers, sourceLocation: #_sourceLocation)
                await transport.disconnect()
            }

            @Test("Cross-origin redirect reply to notifications/initialized logs a warning and does not wake standalone GET")
            func crossOriginRedirectOnInitializedDoesNotWakeStandaloneGET() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let gets = Mutex(0)
                let initReply = Data(
                    #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
                        .utf8)
                server.respond = { request in
                    if request.method == "GET" {
                        gets.withLock { $0 += 1 }
                        return (405, [:], Data())
                    }
                    let text = String(decoding: request.body, as: UTF8.self)
                    if text.contains("notifications/initialized") {
                        return (307, ["Location": "\(other.baseURL)/landed"], Data())
                    }
                    return (
                        200,
                        ["Content-Type": "application/json", HTTPHeaderName.sessionID: "origin-session"],
                        initReply
                    )
                }
                other.routes["/landed"] = (202, [:], Data())

                let log = CapturingLogHandler(minimumLevel: .debug)
                let transport = HTTPClientTransport(
                    endpoint: URL(string: "\(server.baseURL)/mcp")!,
                    configuration: .ephemeral,
                    opensStandaloneStream: true,
                    sessionIDWaitTimeout: .seconds(60),
                    logger: Logger(label: "mcp.test.redirect-initialized-loopback") { _ in log })
                try await transport.connect()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
                await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
                #expect(await eventually { log.messages.contains { $0.contains("Starting SSE retry loop") } })
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

                #expect(other.requests.map(\.path) == ["/landed"])
                #expect(
                    log.messages.contains(
                        "Ignoring notifications/initialized on a response redirected across origins"))
                #expect(!log.messages.contains { $0.contains("Session readiness signal triggered for SSE task") })
                #expect(gets.withLock { $0 } == 0)
                await transport.disconnect()
            }
        }
    #endif

    /// Authorizes a request to every path but `/landed`, for which it returns
    /// `landedHeaders` (default empty, as one whose token expired since the
    /// first request); records the challenges, and the responses it sees with
    /// their `DPoP-Nonce`.
    final class RecordingRedirectAuthorizer: HTTPClientAuthorizer, Sendable {
        let maximumAuthorizationAttempts = 1
        let landedHeaders: [String: String]
        private let state = Mutex<(challenges: [HTTPAuthorizationChallenge], responses: [(url: URL, nonce: String?)])>(
            ([], []))

        init(landedHeaders: [String: String] = [:]) {
            self.landedHeaders = landedHeaders
        }

        var challenges: [HTTPAuthorizationChallenge] { state.withLock { $0.challenges } }
        var responses: [(url: URL, nonce: String?)] { state.withLock { $0.responses } }

        func authorizationHeaders(for url: URL, method: String) -> [String: String] {
            guard url.path != "/landed" else { return landedHeaders }
            return [
                "Authorization": CredentialHeadersAuthorizer.authorization,
                "DPoP": CredentialHeadersAuthorizer.proof(for: method, url),
            ]
        }

        func didReceiveResponse(headers: [String: String], for url: URL) async {
            let nonce = headers.first { $0.key.lowercased() == "dpop-nonce" }?.value
            state.withLock { $0.responses.append((url, nonce)) }
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            state.withLock { $0.challenges.append(challenge) }
            return .unhandled
        }
    }

    /// Authorizes the first request, and waits in the call for a redirect's
    /// headers until that call is cancelled.
    final class RedirectWaitingAuthorizer: HTTPClientAuthorizer, Sendable {
        let maximumAuthorizationAttempts = 1
        /// Yields when the call for the redirect starts.
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        /// Yields when that call is cancelled.
        let (cancelled, cancelledContinuation) = AsyncStream<Void>.makeStream()

        func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
            guard url.path == "/landed" else { return ["Authorization": "Bearer t"] }
            enteredContinuation.yield()
            do {
                // Ends only by cancellation.
                try await Task.sleep(for: .seconds(3600))
            } catch {
                cancelledContinuation.yield()
                throw error
            }
            return ["Authorization": "Bearer t"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            .unhandled
        }
    }

    /// Opens once; every wait returns after that.
    actor AuthorizerGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !opened else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// An authorizer that suspends in `prepare(for:session:)`, in
    /// `authorizationHeaders(for:method:)` or in `handleChallenge(_:session:)`
    /// until its gate opens, as one refreshing a token or reading the
    /// Keychain does.
    final class SuspendingAuthorizer: HTTPClientAuthorizer, Sendable {
        enum Stage { case prepare, headers, challenge }

        let maximumAuthorizationAttempts = 3
        let stage: Stage
        let gate = AuthorizerGate()
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()

        init(suspendingIn stage: Stage) { self.stage = stage }

        func prepare(for endpoint: URL, session: URLSession) async throws {
            guard stage == .prepare else { return }
            enteredContinuation.yield()
            await gate.wait()
        }
        func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
            if stage == .headers {
                enteredContinuation.yield()
                await gate.wait()
            }
            return ["Authorization": "Bearer t"]
        }
        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            guard stage == .challenge else { return .unhandled }
            enteredContinuation.yield()
            await gate.wait()
            return .retry
        }
    }

    /// An actor conformer that suspends its `number`th
    /// `authorizationHeaders(for:method:)` call for requests with `method`
    /// (any, when `nil`) until its gate opens, as one reading a Keychain item
    /// behind Face ID does.
    actor HeaderSuspendingAuthorizer: HTTPClientAuthorizer {
        nonisolated let maximumAuthorizationAttempts = 1
        nonisolated let gate = AuthorizerGate()
        /// Yields when the suspending call starts.
        nonisolated let entered: AsyncStream<Void>
        private let enteredContinuation: AsyncStream<Void>.Continuation
        private let number: Int
        private let method: String?
        private var calls = 0

        init(suspendingCall number: Int, method: String? = nil) {
            (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
            self.number = number
            self.method = method
        }

        func authorizationHeaders(for url: URL, method: String) async -> [String: String] {
            if self.method == nil || self.method == method {
                calls += 1
                if calls == number {
                    enteredContinuation.yield()
                    await gate.wait()
                }
            }
            return ["Authorization": "Bearer t"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            .unhandled
        }
    }

    /// The requests a mock server or a `requestModifier` saw, in order.
    actor SentRequestLog {
        private(set) var requests: [URLRequest] = []

        /// Records `request` and returns how many have been recorded.
        func append(_ request: URLRequest) -> Int {
            requests.append(request)
            return requests.count
        }

        var methods: [String?] { requests.map(\.httpMethod) }
        var sessionIDs: [String?] { requests.map { $0.value(forHTTPHeaderField: "Mcp-Session-Id") } }
    }

    /// Never answers and never calls its client.
    private final class SilentURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {}
        override func stopLoading() {}
    }

    /// Reports two responses for one request, each with half of a JSON-RPC
    /// response that is valid only when the halves are joined.
    private final class TwoResponsesURLProtocol: URLProtocol {
        /// The client cancels the task at the second response, so the calls
        /// after it end at `stopLoading()`: see ``URLProtocolStop``.
        private let stop = URLProtocolStop()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","#.utf8)) }
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didLoad: Data(#""id":"r1","result":{}}"#.utf8)) }
            stop.ifLoading(self) { [self] in client?.urlProtocolDidFinishLoading(self) }
        }
        override func stopLoading() { stop.stop() }
    }

    /// Answers a request with the first half of a JSON-RPC response and keeps
    /// the body open; it never calls its client again.
    private final class PartialBodyURLProtocol: URLProtocol {
        /// Yields once a POST's partial body has been sent.
        static let (postBodyStarted, postBodyStartedContinuation) = AsyncStream<Void>.makeStream()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":"r1","#.utf8))
            if request.httpMethod == "POST" { Self.postBodyStartedContinuation.yield() }
        }
        override func stopLoading() {}
    }

    /// Answers each request with an `application/json` body in chunks of at
    /// most 1 MiB, as the script of its session says, and records the bytes
    /// delivered.
    private final class LongJSONBodyURLProtocol: URLProtocol {
        struct Script: Sendable {
            var length: Int
            var contentLength: Int? = nil
            /// Once more bytes than this went out (-1: before the first
            /// chunk), the body waits up to 30 s for the loading to stop
            /// before it sends the rest or ends.
            var pauseAfter: Int? = nil
        }

        /// `@unchecked Sendable`: `lock` guards its state.
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var bytes = 0
            private var stopped = false

            func delivered(_ count: Int) { lock.withLock { bytes += count } }
            func stop() { lock.withLock { stopped = true } }

            /// The bytes delivered, once the loading stopped or all chunks went out.
            func deliveredWhenStopped() async throws -> Int {
                let deadline = ContinuousClock.now + .seconds(30)
                while !lock.withLock({ stopped }) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                return lock.withLock { bytes }
            }
        }

        static let chunk = 1 << 20
        private static let keyHeader = "X-Long-Body-Key"
        private static let lock = NSLock()
        /// `nonisolated(unsafe)`: `lock` guards it.
        nonisolated(unsafe) private static var scripts: [String: (Script, Log)] = [:]

        /// A configuration whose requests get `script`, and the log of their bodies.
        static func configuration(_ script: Script) -> (URLSessionConfiguration, Log) {
            let key = UUID().uuidString
            let log = Log()
            lock.withLock { scripts[key] = (script, log) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LongJSONBodyURLProtocol.self]
            configuration.httpAdditionalHeaders = [keyHeader: key]
            return (configuration, log)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        /// Ends the client calls at `stopLoading()`: see ``URLProtocolStop``.
        private let stop = URLProtocolStop()
        private let stateLock = NSLock()
        private var log: Log?

        override func startLoading() {
            let key = request.value(forHTTPHeaderField: Self.keyHeader) ?? ""
            guard let url = request.url, let (script, log) = Self.lock.withLock({ Self.scripts[key] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            stateLock.withLock { self.log = log }
            var headers = ["Content-Type": "application/json"]
            if let contentLength = script.contentLength { headers["Content-Length"] = String(contentLength) }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            let loader = SendableURLProtocol(self)
            // A thread of its own: the stream blocks while it waits, which on a
            // Dispatch thread would hold one of Swift's pool on Linux.
            Thread.detachNewThread { loader.value.stream(script) }
        }

        private func stream(_ script: Script) {
            var sent = 0
            var paused = false
            while true {
                guard !stop.isStopped else { return }
                if let pauseAfter = script.pauseAfter, sent > pauseAfter, !paused {
                    paused = true
                    let deadline = Date().addingTimeInterval(30)
                    while !stop.isStopped && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
                    guard !stop.isStopped else { return }
                }
                guard sent < script.length else { break }
                let count = min(Self.chunk, script.length - sent)
                sent += count
                stop.ifLoading(self) { [self] in
                    // Counted first, so the count is in place once the client has the bytes.
                    stateLock.withLock { log }?.delivered(count)
                    client?.urlProtocol(self, didLoad: Data(repeating: 0x20, count: count))
                }
            }
            stop.ifLoading(self) { [self] in
                stateLock.withLock { log }?.stop()
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {
            stop.stop()
            stateLock.withLock { log }?.stop()
        }
    }

    @Suite("HTTP client transport sessions")
    struct HTTPClientTransportSessionTests {
        let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
        let request = Data(#"{"jsonrpc":"2.0","id":"r1","method":"tools/list"}"#.utf8)
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)

        func makeTransport(
            opensStandaloneStream: Bool = false,
            sessionIDWaitTimeout: Duration = .seconds(10),
            protocolVersion: String = Version.latestHandshake,
            authorizer: (any HTTPClientAuthorizer)? = nil,
            requestModifier: @escaping @Sendable (inout URLRequest) async throws -> Void = { _ in },
            logger: Logger? = nil,
            _ handler: @escaping @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)
        ) async -> HTTPClientTransport {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            // Avoid the init connection-limit warning, which log-asserting tests would capture.
            configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
            await IsolatedMockURLProtocol.setHandler(key: key, handler)
            return HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: opensStandaloneStream,
                sessionIDWaitTimeout: sessionIDWaitTimeout, protocolVersion: protocolVersion,
                authorizer: authorizer, requestModifier: requestModifier, logger: logger)
        }

        func reply(_ status: Int, headers: [String: String] = [:]) -> (HTTPURLResponse, Data) {
            (
                HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                Data()
            )
        }

        #if canImport(FoundationNetworking)
            // With a URL cache, swift-corelibs-foundation can fail a task
            // cancelled during its cache lookup after it has left the session's
            // registry, which traps.
            @Test("The streaming session has no URL cache, and the configuration it was given keeps its own")
            func streamingSessionHasNoURLCache() {
                let configuration = URLSessionConfiguration.ephemeral
                let cache = configuration.urlCache
                #expect(cache != nil)
                let streaming = StreamingSession(configuration: configuration)
                defer { streaming.invalidate() }
                #expect(streaming.session.configuration.urlCache == nil)
                #expect(configuration.urlCache === cache)
            }
        #endif

        @Test(
            "A request whose authorizer is awaited across disconnect() fails instead of trapping",
            arguments: [SuspendingAuthorizer.Stage.prepare, .challenge])
        func disconnectDuringAuthorization(stage: SuspendingAuthorizer.Stage) async throws {
            let authorizer = SuspendingAuthorizer(suspendingIn: stage)
            let transport = await makeTransport(authorizer: authorizer) { [self] _ in
                reply(stage == .challenge ? 401 : 202)
            }
            try await transport.connect()
            let send = Task { [request] in try await transport.send(request) }
            for await _ in authorizer.entered { break }
            await transport.disconnect()
            await authorizer.gate.open()
            let result = await outcome(within: .seconds(5)) { try await send.value }
            #expect(result.error is MCPError)
        }

        @Test("disconnect while header building suspends fails the request without sending it")
        func disconnectWhileBuildingHeaders() async throws {
            let authorizer = SuspendingAuthorizer(suspendingIn: .headers)
            let log = SentRequestLog()
            let transport = await makeTransport(authorizer: authorizer) { [self] request in
                _ = await log.append(request)
                return reply(202)
            }
            try await transport.connect()
            let send = Task { [request] in try await transport.send(request) }
            for await _ in authorizer.entered { break }
            await transport.disconnect()
            await authorizer.gate.open()
            let result = await outcome(within: .seconds(5)) { try await send.value }
            #expect(result.mcpError == .connectionClosed, "\(result)")
            #expect(await log.requests.isEmpty)
        }

        @Test("A session ID replaced while the authorizer suspends is the one sent")
        func sessionReplacedWhileAuthorizerSuspends() async throws {
            let authorizer = HeaderSuspendingAuthorizer(suspendingCall: 2)
            let log = SentRequestLog()
            let transport = await makeTransport(authorizer: authorizer) { [self] request in
                // The first reply assigns s1, the second replaces it with s2.
                let count = await log.append(request)
                return reply(202, headers: count <= 2 ? ["Mcp-Session-Id": "s\(count)"] : [:])
            }
            try await transport.connect()
            try await transport.send(notification)
            let suspended = Task { [notification] in try await transport.send(notification) }
            for await _ in authorizer.entered { break }
            try await transport.send(notification)
            #expect(await transport.sessionID == "s2")

            await authorizer.gate.open()
            try await suspended.value
            #expect(await log.sessionIDs == [nil, "s1", "s2"])
            await transport.disconnect()
        }

        @Test("A session dropped while the requestModifier suspends is not sent")
        func sessionDroppedWhileModifierSuspends() async throws {
            let gate = AuthorizerGate()
            let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
            let calls = Counter()
            let seen = SentRequestLog()
            let log = SentRequestLog()
            let transport = await makeTransport(
                requestModifier: { request in
                    _ = await seen.append(request)
                    await calls.increment()
                    if await calls.value == 2 {
                        enteredContinuation.yield()
                        await gate.wait()
                    }
                }
            ) { [self] request in
                // The first reply assigns s1; a 404 to the second, which
                // carried it, ends the session.
                switch await log.append(request) {
                case 1: return reply(202, headers: ["Mcp-Session-Id": "s1"])
                case 2: return reply(404)
                default: return reply(202)
                }
            }
            try await transport.connect()
            try await transport.send(notification)
            let suspended = Task { [notification] in try await transport.send(notification) }
            for await _ in entered { break }
            await #expect {
                try await transport.send(notification)
            } throws: { error in
                guard case .transportError(let status as HTTPStatusError) = error as? MCPError else { return false }
                return status.isSessionExpired
            }
            #expect(await transport.sessionID == nil)

            await gate.open()
            try await suspended.value
            // The modifier saw the session ID of the moment it ran; the
            // request went out without the session that ended meanwhile.
            #expect(await seen.sessionIDs == [nil, "s1", "s1"])
            #expect(await log.sessionIDs == [nil, "s1", nil])
            await transport.disconnect()
        }

        @Test("The GET stream sets the session ID after the authorizer")
        func getStreamSessionIDAfterAuthorizer() async throws {
            let authorizer = HeaderSuspendingAuthorizer(suspendingCall: 1, method: "GET")
            try await expectGETCarriesReplacedSessionID(
                authorizer: authorizer, entered: authorizer.entered, gate: authorizer.gate)
        }

        @Test("The GET stream sets the session ID after its requestModifier")
        func getStreamSessionIDAfterModifier() async throws {
            let gate = AuthorizerGate()
            let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
            let gets = Counter()
            try await expectGETCarriesReplacedSessionID(
                requestModifier: { request in
                    guard request.httpMethod == "GET" else { return }
                    await gets.increment()
                    if await gets.value == 1 {
                        enteredContinuation.yield()
                        await gate.wait()
                    }
                },
                entered: entered, gate: gate)
        }

        /// Opens the GET stream on a session `s1`, holds the GET's header
        /// building until `gate` opens (it yields on `entered`), replaces the
        /// session ID with `s2` meanwhile, and checks that the GET carries `s2`.
        func expectGETCarriesReplacedSessionID(
            authorizer: (any HTTPClientAuthorizer)? = nil,
            requestModifier: @escaping @Sendable (inout URLRequest) async throws -> Void = { _ in },
            entered: AsyncStream<Void>, gate: AuthorizerGate
        ) async throws {
            let log = SentRequestLog()
            let transport = await makeTransport(
                opensStandaloneStream: true, authorizer: authorizer, requestModifier: requestModifier
            ) { [self] request in
                let count = await log.append(request)
                // No GET stream: the loop ends after the first GET.
                if request.httpMethod == "GET" { return reply(405) }
                return reply(202, headers: ["Mcp-Session-Id": count == 1 ? "s1" : "s2"])
            }
            try await transport.connect()
            try await transport.send(notification)
            for await _ in entered { break }
            try await transport.send(notification)
            #expect(await transport.sessionID == "s2")

            await gate.open()
            #expect(await eventually { await log.methods.contains("GET") })
            let get = await log.requests.first { $0.httpMethod == "GET" }
            #expect(get?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s2")
            await transport.disconnect()
        }

        @Test("opensStandaloneStream: false opens no GET stream and stores sessionIDWaitTimeout as a Duration")
        func opensStandaloneStreamFalseAndSessionIDWaitTimeoutDuration() async throws {
            let log = SentRequestLog()
            let transport = await makeTransport(
                opensStandaloneStream: false,
                sessionIDWaitTimeout: .milliseconds(50)
            ) { [self] request in
                _ = await log.append(request)
                return reply(202, headers: ["Mcp-Session-Id": "session-1"])
            }
            #expect(await transport.sessionIDWaitTimeout == .milliseconds(50))

            try await transport.connect()
            try await transport.send(notification)
            #expect(await transport.sessionID == "session-1")
            // Past sessionIDWaitTimeout: no standalone GET stream opens when opensStandaloneStream is false.
            try await Task.sleep(for: .milliseconds(100))
            await transport.disconnect()

            #expect(await log.methods == ["POST"])
        }

        @Test("connect() after disconnect() throws connectionClosed instead of losing messages")
        func reconnect() async throws {
            let transport = await makeTransport { [self] _ in reply(202) }
            let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
            try await transport.connect()
            try await transport.send(notification)
            await transport.disconnect()
            await #expect(throws: MCPError.connectionClosed) { try await transport.connect() }
        }

        @Test("A 2026-07-28 server/discover reply with Mcp-Session-Id opens no GET, and the next POST carries no session ID")
        func statelessReplySessionID() async throws {
            actor Sent {
                private(set) var httpMethods: [String] = []
                private(set) var sessionIDs: [String?] = []
                func record(_ request: URLRequest) {
                    httpMethods.append(request.httpMethod ?? "")
                    sessionIDs.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
            }
            let sent = Sent()
            // With a timeout this long, only a session ID ends the GET stream's wait while the
            // transport is connected: no didNegotiate here switches the transport.
            let transport = await makeTransport(opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(3600)) { [endpoint] request in
                await sent.record(request)
                guard request.httpMethod == "POST",
                    let body = request.readBody(),
                    let message = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                    let id = message["id"] as? Int
                else {
                    return (HTTPURLResponse(url: endpoint, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: [:])!, Data())
                }
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", HTTPHeaderName.sessionID: "stray"])!
                return (response, Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"resultType":"complete"}}"#.utf8))
            }
            try await transport.connect()

            try await transport.send(
                Data(
                    #"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#.utf8))
            #expect(await transport.sessionID == nil)
            try await transport.send(
                Data(
                    #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#.utf8))
            #expect(await transport.sessionID == nil)
            // disconnect() ends the GET stream's wait with the transport closed: it sends no GET.
            await transport.disconnect()

            #expect(await sent.httpMethods == ["POST", "POST"])
            #expect(await sent.sessionIDs == [nil, nil])
        }

        @Test("A transport configured for 2026-07-28 ignores Mcp-Session-Id even when the message omits _meta")
        func statelessConfiguredTransportIgnoresSessionID() async throws {
            actor Sent {
                private(set) var httpMethods: [String] = []
                private(set) var sessionIDs: [String?] = []
                func record(_ request: URLRequest) {
                    httpMethods.append(request.httpMethod ?? "")
                    sessionIDs.append(request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                }
            }
            let sent = Sent()
            let transport = await makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50), protocolVersion: Version.v2026_07_28
            ) { [endpoint] request in
                await sent.record(request)
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", HTTPHeaderName.sessionID: "stray"])!
                return (response, Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
            }
            try await transport.connect()

            // Message carries no _meta protocolVersion; transport's configured protocolVersion is 2026-07-28.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
            #expect(await transport.sessionID == nil)
            // Past sessionIDWaitTimeout: no standalone GET stream opens for a stateless revision.
            try await Task.sleep(for: .milliseconds(100))
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8))
            #expect(await transport.sessionID == nil)
            await transport.disconnect()

            #expect(await sent.httpMethods == ["POST", "POST"])
            #expect(await sent.sessionIDs == [nil, nil])
        }

        @Test("A 2026-07-28 transport falling back to handshake initialize records Mcp-Session-Id and opens GET")
        func statelessConfiguredTransportHandshakeFallbackKeepsSessionID() async throws {
            actor Recorded {
                private(set) var initializedSessionID: String?
                private(set) var initializedVersion: String?
                private(set) var getSessionID: String?
                func recordInitialized(sessionID: String?, version: String?) {
                    initializedSessionID = sessionID
                    initializedVersion = version
                }
                func recordGET(sessionID: String?) {
                    getSessionID = sessionID
                }
            }
            let recorded = Recorded()
            let transport = await makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50), protocolVersion: Version.v2026_07_28
            ) { [endpoint] request in
                if request.httpMethod == "GET" {
                    await recorded.recordGET(sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID))
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: [:])!
                    return (response, Data())
                }
                let body = request.readBody() ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let method = json["method"] as? String
                let id = json["id"]
                if method == DiscoverServer.name {
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                    let reply = try JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": id as Any,
                        "error": ["code": -32601, "message": "Method not found"],
                    ])
                    return (response, reply)
                }
                if method == Initialize.name {
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json", HTTPHeaderName.sessionID: "hs-sess"])!
                    let reply = try JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": id as Any,
                        "result": [
                            "protocolVersion": Version.v2025_11_25,
                            "capabilities": [String: Any](),
                            "serverInfo": ["name": "legacy", "version": "1"],
                        ],
                    ])
                    return (response, reply)
                }
                if method == InitializedNotification.name {
                    await recorded.recordInitialized(
                        sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID),
                        version: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion))
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!
                    return (response, Data())
                }
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!
                return (response, Data())
            }
            let client = Client(info: .init(name: "c", version: "1"), configuration: .init(protocolMode: .automatic))
            try await client.connect(transport: transport)

            #expect(await transport.sessionID == "hs-sess")
            #expect(await recorded.initializedSessionID == "hs-sess")
            #expect(await recorded.initializedVersion == Version.v2025_11_25)
            #expect(await eventually { await recorded.getSessionID == "hs-sess" })

            await client.disconnect()
        }

        @Test("acceptStandaloneStream rejects a late 200 reply after switching to stateless, on 2026-07-28, or disconnecting")
        func acceptStandaloneStreamRejectsAfterStatelessOrDisconnect() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            await IsolatedMockURLProtocol.setHandler(key: key) { [endpoint] _ in
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream", HTTPHeaderName.sessionID: "stray"])!
                return (response, Data("data: {}\n\n".utf8))
            }
            let session = URLSession(configuration: configuration)
            let streaming = StreamingSession(configuration: configuration)
            defer {
                streaming.invalidate(along: session)
            }

            func makeReply() async throws -> HTTPClientTransport.EventStreamReply {
                let (body, _) = try await session.responseBody(for: URLRequest(url: endpoint), streaming: streaming)
                return HTTPClientTransport.EventStreamReply(
                    stream: body, statusCode: 200,
                    headers: [HTTPHeaderName.sessionID: "stray"], sessionID: "stray", sentSessionID: nil)
            }

            // Case 1: transport switched to stateless while GET was in flight.
            let statelessTransport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await statelessTransport.connect()
            await statelessTransport.didNegotiate(protocolVersion: Version.v2026_07_28)
            let statelessReply = try await makeReply()
            await #expect(throws: CancellationError.self) {
                try await statelessTransport.acceptStandaloneStream(statelessReply)
            }
            #expect(await statelessTransport.sessionID == nil)
            await statelessTransport.disconnect()

            // Case 2: transport initialized with 2026-07-28 (before didNegotiate).
            let configuredStateless = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                protocolVersion: Version.v2026_07_28)
            try await configuredStateless.connect()
            let configuredReply = try await makeReply()
            await #expect(throws: CancellationError.self) {
                try await configuredStateless.acceptStandaloneStream(configuredReply)
            }
            #expect(await configuredStateless.sessionID == nil)
            await configuredStateless.disconnect()

            // Case 3: transport disconnected while GET was in flight.
            let disconnectedTransport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await disconnectedTransport.connect()
            await disconnectedTransport.disconnect()
            let disconnectedReply = try await makeReply()
            await #expect(throws: CancellationError.self) {
                try await disconnectedTransport.acceptStandaloneStream(disconnectedReply)
            }
            #expect(await disconnectedTransport.sessionID == nil)
        }

        @Test("abandonRequest returns true and cancels the POST before didNegotiate on a 2026-07-28 transport")
        func abandonRequestReturnsTrueBeforeDidNegotiateOnStatelessTransport() async throws {
            let gate = AuthorizerGate()
            let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
            let transport = await makeTransport(
                opensStandaloneStream: false, protocolVersion: Version.v2026_07_28
            ) { [self] _ in
                enteredContinuation.yield()
                await gate.wait()
                return reply(200)
            }
            try await transport.connect()

            let send = Task { try await transport.send(request) }
            for await _ in entered { break }

            // Before didNegotiate, protocolVersion is 2026-07-28 (no sessions), so abandoning
            // the request reports true (peer learns via closed POST) and ends the in-flight send.
            let handled = await transport.abandonRequest(.string("r1"))
            #expect(handled == true)
            await gate.open()
            let finished = await outcome(within: .seconds(10)) { try await send.value }
            #expect(!finished.didTimeOut, "abandoned POST did not finish")
            await transport.disconnect()
        }

        @Test("disconnect() ends a notification's POST that waits for its response")
        func disconnectEndsNotificationPost() async throws {
            let gate = AuthorizerGate()
            let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
            let transport = await makeTransport { [self] _ in
                enteredContinuation.yield()
                await gate.wait()
                return reply(202)
            }
            let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
            try await transport.connect()
            let send = Task { try await transport.send(notification) }
            for await _ in entered { break }
            await transport.disconnect()
            let result = await outcome(within: .seconds(5)) { try await send.value }
            await gate.open()
            #expect(result.error != nil)
        }

        @Test("A response body requested from a cancelled task fails promptly")
        func cancelledBeforeStart() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SilentURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let streaming = StreamingSession(configuration: configuration)
            defer { streaming.invalidate(along: session) }
            let task = Task { [endpoint] in
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await session.responseBody(for: URLRequest(url: endpoint), streaming: streaming)
            }
            let result = await outcome(within: .seconds(2)) { try await task.value }
            #expect(result.error != nil, "\(result)")
        }

        @Test("A response body read from a task cancelled while it arrives throws instead of ending early")
        func cancelledDuringBody() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PartialBodyURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let streaming = StreamingSession(configuration: configuration)
            defer { streaming.invalidate(along: session) }
            let (responded, respondedContinuation) = AsyncStream<Void>.makeStream()
            let read = Task { [endpoint] in
                let (body, _) = try await session.responseBody(for: URLRequest(url: endpoint), streaming: streaming)
                respondedContinuation.yield()
                return try await body.collect()
            }
            for await _ in responded { break }
            read.cancel()
            let result = await outcome(within: .seconds(5)) { try await read.value }
            #if canImport(FoundationNetworking)
                #expect(result.error is CancellationError)
            #else
                // `URLSession.AsyncBytes` throws its own error.
                #expect(result.error != nil, "\(result)")
            #endif
        }

        @Test("A request cancelled while its JSON response arrives delivers no part of it")
        func cancelledDuringJSONResponse() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PartialBodyURLProtocol.self]
            let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            let send = Task { [request] in try await transport.send(request) }
            for await _ in PartialBodyURLProtocol.postBodyStarted { break }
            send.cancel()
            let result = await outcome(within: .seconds(5)) { try await send.value }
            #expect(result.error != nil)
            await transport.disconnect()
            var delivered: [String] = []
            for try await data in await transport.receive() { delivered.append(String(decoding: data, as: UTF8.self)) }
            #expect(delivered.isEmpty)
        }

        @Test("A JSON response body over 16 MiB fails the request and is not read further", .timeLimit(.minutes(2)))
        func oversizedJSONBody() async throws {
            let limit = ServerSentEventParser.maxEventLength
            let chunk = LongJSONBodyURLProtocol.chunk
            // The body pauses past the limit until the client stops it, so the
            // bytes delivered show where the client stopped reading.
            let (configuration, log) = LongJSONBodyURLProtocol.configuration(.init(length: 40 * chunk, pauseAfter: limit))
            let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                (error as? MCPError) == .internalError("JSON response body longer than 16 MiB")
            }
            let delivered = try await log.deliveredWhenStopped()
            #expect(delivered == limit + chunk, "\(delivered) bytes were delivered")
            await transport.disconnect()
            var messages = 0
            for try await _ in await transport.receive() { messages += 1 }
            #expect(messages == 0)
        }

        @Test("A JSON response with a Content-Length over 16 MiB fails before its body is read", .timeLimit(.minutes(2)))
        func oversizedJSONContentLength() async throws {
            let chunk = LongJSONBodyURLProtocol.chunk
            // The body waits before its first chunk until the client stops it.
            let (configuration, log) = LongJSONBodyURLProtocol.configuration(
                .init(length: 40 * chunk, contentLength: 40 * chunk, pauseAfter: -1))
            let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                (error as? MCPError) == .internalError("JSON response body longer than 16 MiB")
            }
            let delivered = try await log.deliveredWhenStopped()
            #expect(delivered == 0, "\(delivered) bytes were delivered")
            await transport.disconnect()
        }

        @Test("A custom Content-Length limit cancels before reading", .timeLimit(.minutes(2)))
        func configuredJSONContentLength() async throws {
            let chunk = LongJSONBodyURLProtocol.chunk
            // The body waits before its first chunk until the client stops it.
            let (configuration, log) = LongJSONBodyURLProtocol.configuration(
                .init(length: 2 * chunk, contentLength: 2 * chunk, pauseAfter: -1))
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, maximumMessageLength: 1024, opensStandaloneStream: false)
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                (error as? MCPError) == .internalError("JSON response body longer than 1024 bytes")
            }
            let delivered = try await log.deliveredWhenStopped()
            #expect(delivered == 0, "\(delivered) bytes were delivered")
            await transport.disconnect()
        }

        @Test("A JSON response body one byte over 16 MiB fails the request", .timeLimit(.minutes(2)))
        func jsonBodyOneByteOverLimit() async throws {
            let limit = ServerSentEventParser.maxEventLength
            // The body stays open after its last byte until the client stops it.
            let (configuration, log) = LongJSONBodyURLProtocol.configuration(.init(length: limit + 1, pauseAfter: limit))
            let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                (error as? MCPError) == .internalError("JSON response body longer than 16 MiB")
            }
            let delivered = try await log.deliveredWhenStopped()
            #expect(delivered == limit + 1, "\(delivered) bytes were delivered")
            await transport.disconnect()
            var messages = 0
            for try await _ in await transport.receive() { messages += 1 }
            #expect(messages == 0)
        }

        @Test("A JSON body one byte over a custom limit fails", .timeLimit(.minutes(2)))
        func configuredJSONBodyOneByteOver() async throws {
            let limit = 1024
            // The body stays open after its last byte until the client stops it.
            let (configuration, log) = LongJSONBodyURLProtocol.configuration(
                .init(length: limit + 1, pauseAfter: limit))
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, maximumMessageLength: 1024, opensStandaloneStream: false)
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                (error as? MCPError) == .internalError("JSON response body longer than 1024 bytes")
            }
            let delivered = try await log.deliveredWhenStopped()
            #expect(delivered == limit + 1, "\(delivered) bytes were delivered")
            await transport.disconnect()
            var messages = 0
            for try await _ in await transport.receive() { messages += 1 }
            #expect(messages == 0)
        }

        @Test("A JSON response body of 16 MiB is delivered whole", .timeLimit(.minutes(2)))
        func jsonBodyAtLimit() async throws {
            let limit = ServerSentEventParser.maxEventLength
            let (configuration, _) = LongJSONBodyURLProtocol.configuration(.init(length: limit, contentLength: limit))
            let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            try await transport.send(request)
            var delivered: [Data] = []
            for try await data in await transport.receive() {
                delivered.append(data)
                break
            }
            #expect(delivered == [Data(repeating: 0x20, count: limit)])
            await transport.disconnect()
        }

        @Test("Custom, raised and unlimited JSON body limits accept complete bodies",
              .timeLimit(.minutes(2)), arguments: [1024, 20 << 20, Int.max])
        func configuredJSONBodyLimit(limit: Int) async throws {
            let length = limit == .max ? 17 << 20 : limit
            let (configuration, _) = LongJSONBodyURLProtocol.configuration(.init(length: length, contentLength: length))
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, maximumMessageLength: limit, opensStandaloneStream: false)
            try await transport.connect()
            try await transport.send(request)
            var delivered: [Data] = []
            for try await data in await transport.receive() {
                delivered.append(data)
                break
            }
            #expect(delivered == [Data(repeating: 0x20, count: length)])
            await transport.disconnect()
        }

        @Test("A second response for one request fails it instead of joining the bodies")
        func secondResponse() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [TwoResponsesURLProtocol.self]
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            let result = await outcome(within: .seconds(30)) { [request] in try await transport.send(request) }
            #expect(result.error != nil, "\(result)")
            await transport.disconnect()
        }

        @Test(
            "2xx JSON responses match Content-Type case-insensitively per RFC 9110",
            .timeLimit(.minutes(2)),
            arguments: [
                ("Content-Type", "application/json"),
                ("Content-Type", "Application/JSON"),
                ("Content-Type", "APPLICATION/JSON; charset=UTF-8"),
                ("Content-Type", "Application/Json;charset=\"utf-8\""),
                ("Content-Type", "\tapplication/JSON ; version=\"1,2\"; charset=utf-8"),
                ("Content-Type", "application/json;"),
                ("Content-Type", "application/json; ; charset=utf-8"),
                ("Content-Type", "application/json; charset = utf-8"),
                ("Content-Type", "application/json; profile=https://example.com/p"),
                ("Content-Type", "application/json; charset=\"utf-8"),
                // HTTPURLResponse joins repeated header lines with ", " on Darwin and FoundationNetworking.
                ("Content-Type", "application/json, application/json"),
                ("Content-Type", "Application/JSON; charset=UTF-8, application/json"),
                ("content-type", "Application/JSON; charset=UTF-8"),
            ])
        func mixedCaseJSONResponseContentType(headerName: String, contentType: String) async throws {
            let expected = Data(#"{"jsonrpc":"2.0","id":"r1","result":{"tools":[]}}"#.utf8)
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.content-type.json") { _ in logHandler }
            let transport = await makeTransport(logger: logger) { [endpoint] _ in
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [headerName: contentType])!
                return (response, expected)
            }
            try await transport.connect()
            try await transport.send(request)
            await transport.disconnect()
            var received: [Data] = []
            for try await data in await transport.receive() {
                received.append(data)
            }
            #expect(received == [expected], "Expected JSON body for \(headerName): \(contentType)")
            #expect(logHandler.messages.isEmpty, "Unexpected warnings: \(logHandler.messages)")
        }

        @Test(
            "2xx SSE responses match Content-Type case-insensitively per RFC 9110",
            .timeLimit(.minutes(2)),
            arguments: [
                ("Content-Type", "text/event-stream"),
                ("Content-Type", "Text/Event-Stream"),
                ("Content-Type", "TEXT/EVENT-STREAM; charset=utf-8"),
                ("Content-Type", "Text/Event-Stream;charset=\"utf-8\""),
                ("Content-Type", " text/Event-Stream ; charset=UTF-8"),
                ("Content-Type", "text/event-stream;"),
                ("Content-Type", "text/event-stream; charset = utf-8"),
                ("Content-Type", "text/event-stream; charset=\"utf-8"),
                ("Content-Type", "text/event-stream, text/event-stream"),
                ("Content-Type", "Text/Event-Stream; charset=UTF-8, text/event-stream"),
                ("content-type", "Text/Event-Stream; charset=UTF-8"),
            ])
        func mixedCaseSSEResponseContentType(headerName: String, contentType: String) async throws {
            let expected = #"{"jsonrpc":"2.0","id":"r1","result":{"tools":[]}}"#
            let sseBody = Data("data: \(expected)\n\n".utf8)
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.content-type.sse") { _ in logHandler }
            let transport = await makeTransport(logger: logger) { [endpoint] _ in
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [headerName: contentType])!
                return (response, sseBody)
            }
            try await transport.connect()
            try await transport.send(request)
            await transport.disconnect()
            var received: [Data] = []
            for try await data in await transport.receive() {
                received.append(data)
            }
            #expect(received == [Data(expected.utf8)], "Expected SSE event for \(headerName): \(contentType)")
            #expect(logHandler.messages.isEmpty, "Unexpected warnings: \(logHandler.messages)")
        }

        @Test(
            "4xx peer JSON-RPC error responses match Content-Type case-insensitively per RFC 9110",
            .timeLimit(.minutes(2)),
            arguments: [
                (400, "Content-Type", "application/json"),
                (400, "Content-Type", "Application/JSON; charset=UTF-8"),
                (400, "Content-Type", "APPLICATION/JSON"),
                (400, "Content-Type", "Application/Json;charset=\"utf-8\""),
                (400, "Content-Type", "Application/JSON, application/json"),
                (400, "content-type", "Application/JSON; charset=UTF-8"),
                (422, "Content-Type", "Application/JSON; charset=UTF-8"),
                (404, "Content-Type", "Application/JSON; charset=UTF-8"),
                (404, "content-type", "Application/JSON; charset=UTF-8"),
            ])
        func mixedCasePeerErrorResponseContentType(
            statusCode: Int, headerName: String, contentType: String
        ) async throws {
            let errorBody = Data(
                #"{"jsonrpc":"2.0","id":"r1","error":{"code":-32602,"message":"invalid params"}}"#.utf8)
            let initReply = Data(
                #"{"jsonrpc":"2.0","id":"init-1","result":{"protocolVersion":"\#(Version.latestHandshake)","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
                    .utf8)
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.content-type.error") { _ in logHandler }
            let transport = await makeTransport(logger: logger) { [endpoint] incoming in
                let text = incoming.readBody().map { String(decoding: $0, as: UTF8.self) } ?? ""
                if text.contains("\"initialize\"") {
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                "Content-Type": "Application/JSON; charset=UTF-8",
                                HTTPHeaderName.sessionID: "sess-404",
                            ])!,
                        initReply
                    )
                }
                return (
                    HTTPURLResponse(
                        url: endpoint, statusCode: statusCode, httpVersion: "HTTP/1.1",
                        headerFields: [headerName: contentType])!,
                    errorBody
                )
            }
            try await transport.connect()
            if statusCode == 404 {
                let initRequest = Data(
                    #"{"jsonrpc":"2.0","id":"init-1","method":"initialize","params":{"protocolVersion":"\#(Version.latestHandshake)","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                        .utf8)
                try await transport.send(initRequest)
                #expect(await transport.sessionID == "sess-404")
            }
            try await transport.send(request)
            if statusCode == 404 {
                #expect(await transport.sessionID == nil)
            }
            await transport.disconnect()
            var received: [Data] = []
            for try await data in await transport.receive() {
                received.append(data)
            }
            let expectedMessages = statusCode == 404 ? [initReply, errorBody] : [errorBody]
            #expect(received == expectedMessages, "Expected peer JSON-RPC error for \(statusCode) \(headerName): \(contentType)")
            let expectedWarnings = statusCode == 404 ? ["Session has expired"] : []
            #expect(logHandler.messages == expectedWarnings)
        }

        @Test("2xx JSON-RPC error to initialize with mixed-case Content-Type delivers error without adopting sessionID", .timeLimit(.minutes(2)))
        func mixedCaseInitializeErrorDoesNotAdoptSessionID() async throws {
            let errorBody = Data(
                #"{"jsonrpc":"2.0","id":"init-1","error":{"code":-32602,"message":"Unsupported protocol version"}}"#
                    .utf8)
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.content-type.init-error") { _ in logHandler }
            let transport = await makeTransport(logger: logger) { [endpoint] _ in
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "Application/JSON; charset=UTF-8",
                        HTTPHeaderName.sessionID: "rejected-init-sess",
                    ])!
                return (response, errorBody)
            }
            try await transport.connect()
            let initRequest = Data(
                #"{"jsonrpc":"2.0","id":"init-1","method":"initialize","params":{"protocolVersion":"\#(Version.latestHandshake)","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                    .utf8)
            try await transport.send(initRequest)
            #expect(await transport.sessionID == nil)
            await transport.disconnect()
            var received: [Data] = []
            for try await data in await transport.receive() {
                received.append(data)
            }
            #expect(received == [errorBody])
            #expect(logHandler.messages.isEmpty)
        }

        @Test("Client connect and ping complete without hanging on mixed-case JSON and SSE Content-Type", .timeLimit(.minutes(2)))
        func endToEndClientMixedCaseContentType() async throws {
            let transport = await makeTransport { [endpoint] incoming in
                let body = incoming.readBody() ?? Data()
                let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let method = json?["method"] as? String
                if method == Initialize.name {
                    let idValue = json?["id"] ?? 1
                    let initReply = try JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0",
                        "id": idValue,
                        "result": [
                            "protocolVersion": Version.latestHandshake,
                            "capabilities": [String: Any](),
                            "serverInfo": ["name": "test", "version": "1.0"],
                        ] as [String: Any],
                    ])
                    let response = HTTPURLResponse(
                        url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "Application/JSON; charset=UTF-8",
                            HTTPHeaderName.sessionID: "mixed-case-session",
                        ])!
                    return (response, initReply)
                }
                if method == InitializedNotification.name {
                    return (
                        HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                        Data()
                    )
                }
                let idValue = json?["id"] ?? 2
                let payload = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0",
                    "id": idValue,
                    "result": [String: Any](),
                ])
                let sse = Data("data: \(String(decoding: payload, as: UTF8.self))\n\n".utf8)
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "Text/Event-Stream; charset=UTF-8"])!
                return (response, sse)
            }
            let client = Client(info: .init(name: "test", version: "1.0"), configuration: .handshake)
            let result = await outcome(within: .seconds(30)) {
                let initialized = try await client.connect(transport: transport)
                try await client.ping()
                return initialized
            }
            await client.disconnect()
            switch result {
            case .returned(let initialized):
                #expect(initialized.serverInfo?.name == "test")
            case .threw(let error):
                Issue.record("Unexpected error: \(error)")
            case .timedOut:
                Issue.record("Client hung waiting for mixed-case Content-Type response")
            }
        }

        @Test(
            "Unrelated subtypes, parameter substrings, and conflicting Content-Type values are not matched",
            .timeLimit(.minutes(2)),
            arguments: [
                "application/jsonl",
                "application/json-patch+json",
                "application/json+ld",
                "text/event-stream2",
                "text/plain; note=\"application/json\"",
                "text/plain; note=\"text/event-stream\"",
                "; application/json",
                "; text/event-stream",
                // Conflicting comma-joined duplicates (HTTPURLResponse joins repeated header lines with ", ").
                "application/json; charset=utf-8, text/plain",
                "text/plain, application/json",
                "text/event-stream, application/json",
                "application/json,",
                ", application/json",
                "\u{00A0}application/json",
            ])
        func invalidResponseContentTypesRejected(contentType: String) async throws {
            let jsonReply = Data(#"{"jsonrpc":"2.0","id":"r1","result":{"tools":[]}}"#.utf8)
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "mcp.test.content-type.reject") { _ in logHandler }
            let transport200 = await makeTransport(logger: logger) { [endpoint] _ in
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": contentType])!
                return (response, jsonReply)
            }
            try await transport200.connect()
            try await transport200.send(request)
            await transport200.disconnect()
            var received200: [Data] = []
            for try await data in await transport200.receive() {
                received200.append(data)
            }
            #expect(received200.count == 1, "Expected synthesized -32603 fast-fail for Content-Type: \(contentType)")
            let fastFail = String(decoding: try #require(received200.first), as: UTF8.self)
            #expect(
                fastFail.contains(#""id":"r1""#) && fastFail.contains("-32603") && !fastFail.contains("tools"),
                "Should fast-fail without yielding 2xx body for Content-Type: \(contentType), got \(fastFail)")
            #expect(
                logHandler.messages == ["Unexpected content type: \(LogRedaction.peerText(contentType))"],
                "Expected warning for Content-Type: \(contentType), got \(logHandler.messages)")

            let errorBody = Data(
                #"{"jsonrpc":"2.0","id":"r1","error":{"code":-32602,"message":"peer"}}"#.utf8)
            let transport400 = await makeTransport { [endpoint] _ in
                let response = HTTPURLResponse(
                    url: endpoint, statusCode: 400, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": contentType])!
                return (response, errorBody)
            }
            try await transport400.connect()
            await #expect {
                try await transport400.send(request)
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return (underlying as? HTTPStatusError)?.statusCode == 400
            }
            await transport400.disconnect()
            var received400: [Data] = []
            for try await data in await transport400.receive() {
                received400.append(data)
            }
            #expect(received400.isEmpty, "Should not yield 4xx peer error for Content-Type: \(contentType)")
        }

        @Test("HTTPMediaType client response matching stays lenient while server ContentTypeValidator stays strict")
        func httpMediaTypeResponseMatchingBoundaryCases() {
            let acceptedJSON = [
                "application/json",
                "Application/JSON; charset=UTF-8",
                "application/json; ext=\"a\\\"b,c\"",
                "application/json; ext=\"a\\\\\"",
                "application/json; charset = utf-8",
                "application/json; profile=https://example.com/p",
                "application/json; charset=\"utf-8",
                "application/json; trailing=\\",
                "application/json, application/json",
                "Application/JSON; charset=UTF-8, application/json",
            ]
            for value in acceptedJSON {
                #expect(
                    HTTPMediaType.matchesResponseContentType(ContentType.json, value: value),
                    "Expected client match for \(value)")
            }

            let rejectedJSON = [
                "",
                "   ",
                "; application/json",
                "application/jsonl",
                "application/json-patch+json",
                "text/plain; note=\"application/json\"",
                "application/json; charset=utf-8, text/plain",
                "text/plain, application/json",
                "text/event-stream, application/json",
                "application/json,",
                ", application/json",
                "\u{00A0}application/json",
            ]
            for value in rejectedJSON {
                #expect(
                    !HTTPMediaType.matchesResponseContentType(ContentType.json, value: value),
                    "Expected client rejection for \(value)")
            }

            // Server-side ContentTypeValidator remains strict per RFC 9110 §5.6.6 and §5.3.
            let validator = ContentTypeValidator()
            let postContext = HTTPValidationContext(method: "POST")
            for strictRejected in [
                "application/json; charset = utf-8",
                "application/json; charset=\"utf-8",
                "application/json, application/json",
            ] {
                let req = HTTPRequest(method: "POST", headers: [HTTPHeaderName.contentType: strictRejected])
                #expect(validator.validate(req, context: postContext)?.statusCode == 415)
            }
        }

        #if canImport(FoundationNetworking)
            @Test("A transport dropped without disconnect() releases its streaming session")
            func droppedTransportReleasesSession() async throws {
                weak var delegate: StreamingSessionDelegate?
                do {
                    let transport = await makeTransport { [endpoint] _ in
                        (
                            HTTPURLResponse(
                                url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1",
                                headerFields: ["Mcp-Session-Id": "s1"])!, Data()
                        )
                    }
                    delegate = await transport.streamingSession.delegate
                    #expect(delegate != nil)
                    try await transport.connect()
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                }
                let deadline = ContinuousClock.now + .seconds(30)
                while delegate != nil && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(delegate == nil)
            }
        #endif
    }

    // A transport the application drops without calling disconnect() is
    // released, and its GET stream stops.

    /// One test's server: answers POSTs with `postStatus` and each GET as
    /// `getReply` says, and counts the GETs.
    private final class ReleaseTestServer: @unchecked Sendable {
        enum Reply {
            /// An empty reply with this status.
            case status(Int)
            /// A JSON reply with custom headers and body.
            case json(status: Int = 200, headers: [String: String] = [:], body: Data)
            /// A 200 SSE stream with this body, then the end of the stream.
            case events(String)
            /// A 200 SSE stream that stays open; ``write(_:)`` sends on it.
            case open
            /// No response: the GET waits for its headers until the client
            /// stops it. Counted as an open stream.
            case silent
        }

        let key = UUID().uuidString
        private let postStatus: Int
        private let postReply: (@Sendable (URLRequest) -> Reply)?
        private let getReply: @Sendable (Int) -> Reply
        private let lock = NSLock()
        private var gets = 0
        private var eventIDs: [String?] = []
        var requestedEventIDs: [String?] { lock.withLock { eventIDs } }
        private var streams: [ObjectIdentifier: ReleaseTestProtocol] = [:]
        private var closed = 0

        init(
            postStatus: Int = 202,
            postReply: (@Sendable (URLRequest) -> Reply)? = nil,
            getReply: @escaping @Sendable (Int) -> Reply
        ) {
            self.postStatus = postStatus
            self.postReply = postReply
            self.getReply = getReply
            ReleaseTestProtocol.register(self)
        }

        var getCount: Int { lock.withLock { gets } }
        var openStreamCount: Int { lock.withLock { streams.count } }
        /// The open streams the client has closed.
        var closedStreamCount: Int { lock.withLock { closed } }

        func makeTransport(
            opensStandaloneStream: Bool, sessionIDWaitTimeout: Duration = .seconds(10),
            maximumMessageLength: Int = 16 << 20
        ) -> HTTPClientTransport {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ReleaseTestProtocol.self]
            configuration.httpAdditionalHeaders = [ReleaseTestProtocol.keyHeader: key]
            return HTTPClientTransport(
                endpoint: URL(string: "http://127.0.0.1:9/mcp")!,
                session: URLSession(configuration: configuration),
                opensStandaloneStream: opensStandaloneStream,
                sessionIDWaitTimeout: sessionIDWaitTimeout, protocolVersion: Version.latestHandshake,
                maximumMessageLength: maximumMessageLength)
        }

        /// Writes `text` on every open stream.
        func write(_ text: String) {
            let open = lock.withLock { Array(streams.values) }
            for stream in open { stream.write(Data(text.utf8)) }
        }

        fileprivate func start(_ loading: ReleaseTestProtocol) {
            let reply: Reply
            if loading.request.httpMethod == "GET" {
                reply = lock.withLock { () -> Reply in
                    gets += 1
                    eventIDs.append(loading.request.value(forHTTPHeaderField: "Last-Event-ID"))
                    return getReply(gets)
                }
            } else if let postReply {
                reply = postReply(loading.request)
            } else {
                reply = .status(postStatus)
            }
            switch reply {
            case .status(let status):
                loading.reply(status: status, contentType: "application/json", body: nil)
            case .json(let status, let headers, let body):
                loading.reply(status: status, contentType: "application/json", headers: headers, body: body)
            case .events(let body):
                loading.reply(status: 200, contentType: "text/event-stream", body: Data(body.utf8))
            case .open:
                lock.withLock { streams[ObjectIdentifier(loading)] = loading }
                loading.reply(status: 200, contentType: "text/event-stream", body: nil, finish: false)
            case .silent:
                lock.withLock { streams[ObjectIdentifier(loading)] = loading }
            }
        }

        fileprivate func stopped(_ loading: ReleaseTestProtocol) {
            lock.withLock {
                if streams.removeValue(forKey: ObjectIdentifier(loading)) != nil { closed += 1 }
            }
        }
    }

    private final class ReleaseTestProtocol: URLProtocol {
        static let keyHeader = "X-Release-Test-Key"

        private final class Registry: @unchecked Sendable {
            let lock = NSLock()
            var servers: [String: ReleaseTestServer] = [:]
        }
        private static let registry = Registry()

        static func register(_ server: ReleaseTestServer) {
            registry.lock.withLock { registry.servers[server.key] = server }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        /// Ends the client calls at `stopLoading()`: see ``URLProtocolStop``.
        private let stop = URLProtocolStop()
        private let stateLock = NSLock()
        private var server: ReleaseTestServer?

        override func startLoading() {
            let key = request.value(forHTTPHeaderField: Self.keyHeader) ?? ""
            guard let server = Self.registry.lock.withLock({ Self.registry.servers[key] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            stateLock.withLock { self.server = server }
            server.start(self)
        }

        override func stopLoading() {
            stop.stop()
            stateLock.withLock { server }?.stopped(self)
        }

        func reply(
            status: Int, contentType: String, headers: [String: String] = [:], body: Data?, finish: Bool = true
        ) {
            var allHeaders = headers
            allHeaders["Content-Type"] = contentType
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: allHeaders)!
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            if let body { write(body) }
            guard finish else { return }
            stop.ifLoading(self) { [self] in client?.urlProtocolDidFinishLoading(self) }
        }

        func write(_ data: Data) {
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didLoad: data) }
        }
    }

    /// Holds an object weakly, to see when it is released.
    private struct WeakReference<Object: AnyObject & Sendable>: Sendable {
        private weak var object: Object?
        init(_ object: Object?) { self.object = object }

        /// Whether the object is released within `limit`.
        func isReleased(within limit: Duration = .seconds(30)) async -> Bool {
            await eventually(within: limit) { self.object == nil }
        }
    }

    @Suite("HTTP client transport release", .serialized)
    struct HTTPClientTransportReleaseTests {
        @Test("An oversized custom GET event resets the resume ID", arguments: [true, false])
        func customStandaloneLimitResetsResumeID(eventData: Bool) async throws {
            let oversized = eventData
                ? String(repeating: "data: " + String(repeating: "a", count: 512) + "\n", count: 2) + "\n"
                : String(repeating: "a", count: 1025)
            let server = ReleaseTestServer { count in
                count == 1 ? .events("id: first\nretry: 10\ndata: {}\n\n" + oversized) : .status(405)
            }
            let transport = server.makeTransport(opensStandaloneStream: true,
                sessionIDWaitTimeout: .milliseconds(1), maximumMessageLength: 1024)
            try await transport.connect()
            #expect(await eventually { server.getCount == 2 })
            #expect(server.requestedEventIDs == [nil, nil])
            await transport.disconnect()
        }

        @Test("A raised standalone GET limit delivers more than 16 MiB")
        func raisedStandaloneLimit() async throws {
            let message = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
                + String(repeating: " ", count: 17 << 20)
            let server = ReleaseTestServer { count in
                count == 1 ? .events("retry: 10\ndata: " + message + "\n\n") : .status(405)
            }
            let transport = server.makeTransport(opensStandaloneStream: true,
                sessionIDWaitTimeout: .milliseconds(1), maximumMessageLength: 20 << 20)
            try await transport.connect()
            let stream = await transport.receive()
            let result = await outcome(within: .seconds(30)) { () -> Data? in
                var iterator = stream.makeAsyncIterator()
                return try await iterator.next()
            }
            guard case .returned(let data) = result else {
                Issue.record("Expected a large standalone event")
                await transport.disconnect()
                return
            }
            #expect(data == Data(message.utf8))
            await transport.disconnect()
        }

        @Test("A connected transport dropped without disconnect() is released and ends its message stream")
        func releasedWithoutStreaming() async throws {
            let server = ReleaseTestServer { _ in .status(405) }
            var transport: HTTPClientTransport? = server.makeTransport(opensStandaloneStream: false)
            try await transport?.connect()
            let messages = try #require(await transport?.receive())
            let reference = WeakReference(transport)
            transport = nil

            #expect(await reference.isReleased())
            let ended = await outcome(within: .seconds(5)) {
                for try await _ in messages {}
            }
            #expect(!ended.didTimeOut)
            #expect(server.getCount == 0)
        }

        @Test("A transport waiting for a session ID is released, and sends no GET")
        func releasedWhileWaitingForSessionID() async throws {
            let server = ReleaseTestServer { _ in .status(405) }
            var transport: HTTPClientTransport? = server.makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(300))
            try await transport?.connect()
            let reference = WeakReference(transport)
            transport = nil

            #expect(await reference.isReleased())
            // Past the session ID timeout.
            try await Task.sleep(for: .milliseconds(600))
            #expect(server.getCount == 0)
        }

        @Test("A transport reading an open GET stream is released, closes the stream and sends no further GET")
        func releasedWithOpenStream() async throws {
            let server = ReleaseTestServer { _ in .open }
            var transport: HTTPClientTransport? = server.makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50))
            try await transport?.connect()
            let messages = try #require(await transport?.receive())
            #expect(await eventually { server.openStreamCount == 1 })

            // The stream is read: an event's message arrives.
            let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
            server.write("data: \(notification)\n\n")
            let received = await outcome(within: .seconds(5)) { () -> Data? in
                var iterator = messages.makeAsyncIterator()
                return try await iterator.next()
            }
            guard case .returned(let message) = received else {
                Issue.record("No message from the GET stream: \(received)")
                await transport?.disconnect()
                return
            }
            #expect(message.map { String(decoding: $0, as: UTF8.self) } == notification)

            let reference = WeakReference(transport)
            // No further event: the release itself closes the stream.
            transport = nil

            #expect(await reference.isReleased())
            #expect(await eventually { server.closedStreamCount == 1 })
            let gets = server.getCount
            try await Task.sleep(for: .milliseconds(500))
            #expect(server.getCount == gets)
            #expect(gets == 1)
        }

        @Test("A transport waiting to reconnect its GET stream is released and sends no further GET")
        func releasedDuringBackoff() async throws {
            // The first stream sets a short retry interval and ends; later GETs fail.
            let server = ReleaseTestServer { attempt in
                attempt == 1 ? .events("retry: 50\n\n") : .status(500)
            }
            var transport: HTTPClientTransport? = server.makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50))
            try await transport?.connect()
            #expect(await eventually { server.getCount >= 2 })

            let reference = WeakReference(transport)
            transport = nil

            #expect(await reference.isReleased())
            let gets = server.getCount
            // Longer than the next waits of the backoff (50, 100 and 200 ms).
            try await Task.sleep(for: .milliseconds(700))
            #expect(server.getCount == gets)
        }

        @Test("A transport waiting for the headers of its GET stream is released and stops the GET")
        func releasedWhileAwaitingHeaders() async throws {
            let server = ReleaseTestServer { _ in .silent }
            var transport: HTTPClientTransport? = server.makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50))
            try await transport?.connect()
            #expect(await eventually { server.openStreamCount == 1 })

            let reference = WeakReference(transport)
            transport = nil

            // Well within the request timeout (60 s), which would otherwise
            // end the wait.
            #expect(await reference.isReleased())
            #expect(await eventually { server.closedStreamCount == 1 })
            let gets = server.getCount
            try await Task.sleep(for: .milliseconds(300))
            #expect(server.getCount == gets)
            #expect(gets == 1)
        }

        @Test(
            "A client whose connect fails disconnects its transport and is released",
            arguments: [Client.Configuration.default, .handshake])
        func failedConnectReleasesTransport(configuration: Client.Configuration) async throws {
            let server = ReleaseTestServer(postStatus: 500) { _ in .open }
            var transport: HTTPClientTransport? = server.makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50))
            var client: Client? = Client(info: .init(name: "test", version: "1.0"), configuration: configuration)
            do {
                let connecting = try #require(transport)
                await #expect(throws: (any Swift.Error).self) {
                    try await client?.connect(transport: connecting)
                }
            }

            // The client is kept: it no longer holds the transport.
            let reference = WeakReference(transport)
            transport = nil
            #expect(await reference.isReleased())
            #expect(await eventually { server.openStreamCount == 0 })

            let released = WeakReference(client)
            client = nil
            #expect(await released.isReleased())
        }

        @Test("A 200 SSE response to notifications/initialized does not stall opening the standalone GET stream")
        func sseResponseToInitializedNotificationDoesNotStallStandaloneGET() async throws {
            let initBody = Data(
                #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
                    .utf8)
            let server = ReleaseTestServer(
                postReply: { request in
                    let body = request.readBody() ?? Data()
                    if String(decoding: body, as: UTF8.self).contains("notifications/initialized") {
                        return .open
                    }
                    return .json(headers: [HTTPHeaderName.sessionID: "sse-init-session"], body: initBody)
                },
                getReply: { _ in .open }
            )
            let transport = server.makeTransport(opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(60))
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            let sendInitialized = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            }
            // Standalone GET must open while the notifications/initialized SSE response body is still open.
            #expect(await eventually { server.getCount == 1 })
            await transport.disconnect()
            _ = await sendInitialized.result
        }

        @Test("A transport parked on awaitingInitializedSignal is released without disconnect() and sends no GET")
        func releasedWhileAwaitingInitializedNotification() async throws {
            let initBody = Data(
                #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
                    .utf8)
            let server = ReleaseTestServer(
                postReply: { _ in .json(headers: [HTTPHeaderName.sessionID: "leak-init-session"], body: initBody) },
                getReply: { _ in .status(405) }
            )
            var transport: HTTPClientTransport? = server.makeTransport(
                opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(60))
            try await transport?.connect()
            try await transport?.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            let reference = WeakReference(transport)
            transport = nil

            #expect(await reference.isReleased())
            #expect(server.getCount == 0)
        }
    }
#endif  // swift(>=6.1)
