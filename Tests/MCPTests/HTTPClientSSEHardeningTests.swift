#if HTTPClient
@preconcurrency import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("HTTP client bounded seen event IDs")
struct HTTPClientBoundedEventIDSetTests {
    @Test("Default SSE hardening constants match documented limits")
    func defaultConstants() {
        #expect(HTTPClientTransport.listenIdleTimeout == 3600)
        #expect(HTTPClientTransport.maxStreamResumptions == 10)
        #expect(HTTPClientTransport.maxTotalStreamResumptions == 1000)
        #expect(HTTPClientTransport.maxSeenEventIDs == 2048)
    }

    @Test("Evicts oldest entries FIFO while recognizing retained duplicates")
    func evictsOldestFIFO() {
        var seen = HTTPClientTransport.BoundedEventIDSet(capacity: 3)
        #expect(seen.insert("e1") == true)
        #expect(seen.insert("e2") == true)
        #expect(seen.insert("e3") == true)
        #expect(seen.count == 3)

        // Duplicates of retained IDs return false and do not trigger eviction.
        #expect(seen.insert("e1") == false)
        #expect(seen.insert("e2") == false)
        #expect(seen.insert("e3") == false)
        #expect(seen.count == 3)
        #expect(seen.contains("e1"))
        #expect(seen.contains("e2"))
        #expect(seen.contains("e3"))

        // Inserting a 4th ID evicts the oldest ("e1").
        #expect(seen.insert("e4") == true)
        #expect(seen.count == 3)
        #expect(!seen.contains("e1"))
        #expect(seen.contains("e2"))
        #expect(seen.contains("e3"))
        #expect(seen.contains("e4"))
        #expect(seen.insert("e2") == false)
        #expect(seen.insert("e4") == false)

        // Inserting a 5th ID evicts "e2".
        #expect(seen.insert("e5") == true)
        #expect(seen.count == 3)
        #expect(!seen.contains("e2"))
        #expect(seen.contains("e3"))
        #expect(seen.contains("e4"))
        #expect(seen.contains("e5"))

        // Re-inserting an evicted ID succeeds and evicts "e3".
        #expect(seen.insert("e1") == true)
        #expect(seen.count == 3)
        #expect(!seen.contains("e3"))
        #expect(seen.contains("e4"))
        #expect(seen.contains("e5"))
        #expect(seen.contains("e1"))
    }

    @Test("Caps retained count at maxSeenEventIDs under high cardinality")
    func capsAtMaxSeenEventIDs() {
        let limit = HTTPClientTransport.maxSeenEventIDs
        var seen = HTTPClientTransport.BoundedEventIDSet(capacity: limit)
        let total = limit * 2 + 17
        for i in 0..<total {
            #expect(seen.insert("evt-\(i)") == true)
            #expect(seen.count == min(i + 1, limit))
        }
        #expect(seen.count == limit)
        // Oldest entries were evicted; most recent `limit` entries are still detected as duplicates.
        #expect(!seen.contains("evt-0"))
        #expect(!seen.contains("evt-\(total - limit - 1)"))
        #expect(seen.contains("evt-\(total - limit)"))
        #expect(seen.contains("evt-\(total - 1)"))
        #expect(seen.insert("evt-\(total - 1)") == false)
    }

    @Test("Handles capacity 1 and capacity 0 safely")
    func edgeCapacities() {
        var single = HTTPClientTransport.BoundedEventIDSet(capacity: 1)
        #expect(single.insert("a") == true)
        #expect(single.insert("a") == false)
        #expect(single.count == 1)
        #expect(single.insert("b") == true)
        #expect(single.count == 1)
        #expect(!single.contains("a"))
        #expect(single.contains("b"))

        var zero = HTTPClientTransport.BoundedEventIDSet(capacity: 0)
        #expect(zero.insert("a") == true)
        #expect(zero.count == 0)
        #expect(!zero.contains("a"))

        var negative = HTTPClientTransport.BoundedEventIDSet(capacity: -5)
        #expect(negative.capacity == 0)
        #expect(negative.insert("a") == true)
        #expect(negative.count == 0)
        #expect(!negative.contains("a"))
    }

    @Test("Deduplicates and evicts large, empty, and multi-byte event IDs")
    func deduplicatesAndEvictsLargeEventIDs() {
        let sharedPrefix = String(repeating: "a", count: 1 << 20)
        let largeA = sharedPrefix + "1"
        let largeB = sharedPrefix + "2"
        let largeC = sharedPrefix + "3"

        var seen = HTTPClientTransport.BoundedEventIDSet(capacity: 2)
        #expect(seen.insert(largeA) == true)
        #expect(seen.insert(largeA) == false)
        #expect(seen.contains(largeA))
        #expect(!seen.contains(largeB))

        #expect(seen.insert(largeB) == true)
        #expect(seen.count == 2)
        #expect(seen.contains(largeA))
        #expect(seen.contains(largeB))

        // Inserting a 3rd large ID evicts the oldest (largeA).
        #expect(seen.insert(largeC) == true)
        #expect(seen.count == 2)
        #expect(!seen.contains(largeA))
        #expect(seen.contains(largeB))
        #expect(seen.contains(largeC))

        // Re-inserting evicted largeA succeeds and evicts largeB.
        #expect(seen.insert(largeA) == true)
        #expect(seen.count == 2)
        #expect(!seen.contains(largeB))
        #expect(seen.contains(largeC))
        #expect(seen.contains(largeA))

        // Empty and multi-byte UTF-8 IDs hash and deduplicate cleanly.
        var misc = HTTPClientTransport.BoundedEventIDSet(capacity: 2)
        #expect(misc.insert("") == true)
        #expect(misc.insert("") == false)
        #expect(misc.contains(""))
        #expect(misc.insert("événement-🚀") == true)
        #expect(misc.insert("événement-🚀") == false)
        #expect(misc.contains("événement-🚀"))
    }

    @Test("Precomputed digest helpers match string insert and contains semantics")
    func precomputedDigestHelpersMatchStringOperations() {
        let d1 = HTTPClientTransport.BoundedEventIDSet.digest(for: "e1")
        let d2 = HTTPClientTransport.BoundedEventIDSet.digest(for: "e2")
        let d3 = HTTPClientTransport.BoundedEventIDSet.digest(for: "e3")

        var seen = HTTPClientTransport.BoundedEventIDSet(capacity: 2)
        #expect(seen.insert(digest: d1) == true)
        #expect(seen.insert(digest: d1) == false)
        #expect(seen.insert("e1") == false)
        #expect(seen.contains(digest: d1))
        #expect(seen.contains("e1"))

        #expect(seen.insert("e2") == true)
        #expect(seen.contains(digest: d2))
        #expect(seen.insert(digest: d2) == false)
        #expect(seen.count == 2)

        // Inserting a 3rd digest evicts the oldest (d1).
        #expect(seen.insert(digest: d3) == true)
        #expect(seen.count == 2)
        #expect(!seen.contains(digest: d1))
        #expect(!seen.contains("e1"))
        #expect(seen.contains(digest: d2))
        #expect(seen.contains(digest: d3))

        // Re-inserting evicted d1 succeeds and evicts d2.
        #expect(seen.insert(digest: d1) == true)
        #expect(seen.count == 2)
        #expect(!seen.contains(digest: d2))
        #expect(seen.contains(digest: d3))
        #expect(seen.contains(digest: d1))

        var zero = HTTPClientTransport.BoundedEventIDSet(capacity: 0)
        #expect(zero.insert(digest: d1) == true)
        #expect(zero.count == 0)
        #expect(!zero.contains(digest: d1))
    }
}

#if swift(>=6.1)

    private actor SSEHardeningRequests {
        private(set) var all: [URLRequest] = []

        func append(_ request: URLRequest) {
            all.append(request)
        }

        var gets: [URLRequest] { all.filter { $0.httpMethod == "GET" } }
        var posts: [URLRequest] { all.filter { $0.httpMethod == "POST" } }

        func waitFor(_ count: Int, _ method: String, timeout: Duration = .seconds(30)) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !Task.isCancelled && self.count(of: method) < count && ContinuousClock.now < deadline {
                do {
                    try await Task.sleep(for: .milliseconds(10))
                } catch {
                    return false
                }
            }
            return self.count(of: method) >= count
        }

        private func count(of method: String) -> Int {
            all.filter { $0.httpMethod == method }.count
        }
    }

    private actor SSEHardeningTimeouts {
        private(set) var values: [TimeInterval] = []

        func append(_ value: TimeInterval) {
            values.append(value)
        }

        var first: TimeInterval? { values.first }
    }

    @Suite("HTTP client SSE hardening", .serialized)
    struct HTTPClientSSEHardeningTests {
        let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
        let request = Data(#"{"jsonrpc":"2.0","id":"r1","method":"tools/call","params":{"name":"slow"}}"#.utf8)
        let listenRequest = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{}}}"#.utf8)
        let response = #"{"jsonrpc":"2.0","id":"r1","result":{"content":[]}}"#
        let log = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"tick"}}"#
        static let totalCapWarning = "Response stream total resumption limit reached"

        func sse(_ body: String, status: Int = 200) -> (HTTPURLResponse, Data) {
            (
                HTTPURLResponse(
                    url: endpoint, statusCode: status, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream", "Mcp-Session-Id": "s1"])!,
                Data(body.utf8)
            )
        }

        func makeTransport(
            opensStandaloneStream: Bool = false,
            sessionIDWaitTimeout: Duration = .milliseconds(50),
            timeoutIntervalForRequest: TimeInterval? = nil,
            requestModifier: (@Sendable (inout URLRequest) async throws -> Void)? = nil,
            logger: Logger? = nil
        ) -> (HTTPClientTransport, String) {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
            if let timeoutIntervalForRequest {
                configuration.timeoutIntervalForRequest = timeoutIntervalForRequest
            }
            let transport: HTTPClientTransport
            if let requestModifier {
                transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: opensStandaloneStream,
                    sessionIDWaitTimeout: sessionIDWaitTimeout,
                    protocolVersion: Version.latestHandshake,
                    requestModifier: requestModifier,
                    logger: logger
                )
            } else {
                transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: opensStandaloneStream,
                    sessionIDWaitTimeout: sessionIDWaitTimeout,
                    protocolVersion: Version.latestHandshake,
                    logger: logger
                )
            }
            return (transport, key)
        }

        func messages(_ transport: HTTPClientTransport, _ count: Int) async throws -> [String] {
            var out: [String] = []
            for try await data in await transport.receive() {
                out.append(String(decoding: data, as: UTF8.self))
                if out.count == count { break }
            }
            return out
        }

        @Test("Standalone SSE GET carries listenIdleTimeout", .timeLimit(.minutes(2)))
        func standaloneGETUsesListenIdleTimeout() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: true)
            let requests = SSEHardeningRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return sse("id: g1\nretry: 60000\ndata: \n\n")
            }

            try await transport.connect()
            let arrived = await requests.waitFor(1, "GET")
            await transport.disconnect()

            #expect(arrived)
            let get = try #require(await requests.gets.first)
            #expect(get.timeoutInterval == HTTPClientTransport.listenIdleTimeout)
        }

        @Test("POST SSE resumption GET carries listenIdleTimeout while a regular POST keeps the session's", .timeLimit(.minutes(2)))
        func resumptionGETUsesListenIdleTimeout() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: false)
            let requests = SSEHardeningRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: post-1\nretry: 10\ndata: \n\n")
                }
                return sse("id: post-2\ndata: \(response)\n\n")
            }

            try await transport.connect()
            try await transport.send(request)
            #expect(try await messages(transport, 1) == [response])
            await transport.disconnect()

            let post = try #require(await requests.posts.first)
            let get = try #require(await requests.gets.first)
            #expect(post.timeoutInterval == 60)
            #expect(get.timeoutInterval == HTTPClientTransport.listenIdleTimeout)
        }

        @Test(
            "requestModifier overriding timeoutInterval on SSE GET is preserved",
            .timeLimit(.minutes(2)),
            arguments: ["standalone", "resumption"]
        )
        func requestModifierOverridesSSEGETTimeout(path: String) async throws {
            let observedBeforeOverride = SSEHardeningTimeouts()
            let customTimeout: TimeInterval = 123
            let (transport, key) = makeTransport(
                opensStandaloneStream: path == "standalone",
                requestModifier: { request in
                    if request.httpMethod == "GET" {
                        await observedBeforeOverride.append(request.timeoutInterval)
                        request.timeoutInterval = customTimeout
                    }
                }
            )
            let requests = SSEHardeningRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: post-1\nretry: 10\ndata: \n\n")
                }
                if path == "standalone" {
                    return sse("id: g1\nretry: 60000\ndata: \n\n")
                }
                return sse("id: post-2\ndata: \(response)\n\n")
            }

            try await transport.connect()
            if path == "standalone" {
                let arrived = await requests.waitFor(1, "GET")
                #expect(arrived)
            } else {
                try await transport.send(request)
                #expect(try await messages(transport, 1) == [response])
            }
            await transport.disconnect()

            let get = try #require(await requests.gets.first)
            #expect(await observedBeforeOverride.first == HTTPClientTransport.listenIdleTimeout)
            #expect(get.timeoutInterval == customTimeout)
        }

        @Test(
            "requestModifier overriding timeoutInterval on subscriptions/listen POST is preserved",
            .timeLimit(.minutes(2))
        )
        func requestModifierOverridesListenPostTimeout() async throws {
            let observedBeforeOverride = SSEHardeningTimeouts()
            let customTimeout: TimeInterval = 123
            let (transport, key) = makeTransport(
                opensStandaloneStream: false,
                requestModifier: { request in
                    if request.httpMethod == "POST" {
                        await observedBeforeOverride.append(request.timeoutInterval)
                        request.timeoutInterval = customTimeout
                    }
                }
            )
            let requests = SSEHardeningRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return (
                    HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                    Data()
                )
            }

            try await transport.connect()
            try await transport.send(listenRequest)
            await transport.disconnect()

            let post = try #require(await requests.posts.first)
            #expect(await observedBeforeOverride.first == HTTPClientTransport.listenIdleTimeout)
            #expect(post.timeoutInterval == customTimeout)
        }

        @Test("Larger configured timeoutIntervalForRequest (> listenIdleTimeout) is preserved on SSE GETs", .timeLimit(.minutes(2)))
        func largerConfiguredTimeoutIsPreservedOnSSEGet() async throws {
            let customConfigTimeout: TimeInterval = 7200
            let (transport, key) = makeTransport(
                opensStandaloneStream: true,
                timeoutIntervalForRequest: customConfigTimeout
            )
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return (
                    HTTPURLResponse(
                        url: endpoint, statusCode: 405, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/plain"])!,
                    Data()
                )
            }

            try await transport.connect()
            #expect(await requests.waitFor(1, "GET"))
            await transport.disconnect()

            let get = try #require(await requests.gets.first)
            #expect(get.timeoutInterval == customConfigTimeout)
        }

        @Test("Larger configured timeoutIntervalForRequest (> listenIdleTimeout) is preserved on subscriptions/listen POSTs", .timeLimit(.minutes(2)))
        func largerConfiguredTimeoutIsPreservedOnListenPost() async throws {
            let customConfigTimeout: TimeInterval = 7200
            let (transport, key) = makeTransport(
                opensStandaloneStream: false,
                timeoutIntervalForRequest: customConfigTimeout
            )
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return (
                    HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                    Data()
                )
            }

            try await transport.connect()
            try await transport.send(listenRequest)
            await transport.disconnect()

            let post = try #require(await requests.posts.first)
            #expect(post.timeoutInterval == customConfigTimeout)
        }

        @Test(
            "Non-finite configured timeoutIntervalForRequest falls back to listenIdleTimeout",
            .timeLimit(.minutes(2)),
            arguments: ["infinity", "nan"]
        )
        func nonFiniteConfiguredTimeoutFallsBackToListenIdleTimeout(kind: String) async throws {
            let nonFinite: TimeInterval = kind == "infinity" ? .infinity : .nan

            // Standalone SSE GET
            let (getTransport, getKey) = makeTransport(
                opensStandaloneStream: true,
                timeoutIntervalForRequest: nonFinite
            )
            let getRequests = SSEHardeningRequests()
            await IsolatedMockURLProtocol.setHandler(key: getKey) { request in
                await getRequests.append(request)
                return (
                    HTTPURLResponse(
                        url: endpoint, statusCode: 405, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/plain"])!,
                    Data()
                )
            }
            try await getTransport.connect()
            #expect(await getRequests.waitFor(1, "GET"))
            await getTransport.disconnect()

            let get = try #require(await getRequests.gets.first)
            #expect(get.timeoutInterval == HTTPClientTransport.listenIdleTimeout)

            // subscriptions/listen POST
            let (postTransport, postKey) = makeTransport(
                opensStandaloneStream: false,
                timeoutIntervalForRequest: nonFinite
            )
            let postRequests = SSEHardeningRequests()
            await IsolatedMockURLProtocol.setHandler(key: postKey) { request in
                await postRequests.append(request)
                return (
                    HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                    Data()
                )
            }
            try await postTransport.connect()
            try await postTransport.send(listenRequest)
            await postTransport.disconnect()

            let post = try #require(await postRequests.posts.first)
            #expect(post.timeoutInterval == HTTPClientTransport.listenIdleTimeout)
        }

        @Test("Endless progressing resumptions terminate cleanly at maxTotalStreamResumptions", .timeLimit(.minutes(2)))
        func totalResumptionCapTerminatesEndlessProgress() async throws {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "test.sse.hardening", factory: { _ in logHandler })
            let (transport, key) = makeTransport(opensStandaloneStream: false, logger: logger)
            // Exceed maxStreamResumptions (10) so this test proves progress resets the
            // consecutive cap while maxTotalStreamResumptions still bounds the lifetime.
            let totalCap = HTTPClientTransport.maxStreamResumptions + 2
            await transport.setResumptionLimits(maxTotal: totalCap)
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: e0\nretry: 10\ndata: \n\n")
                }
                // Every resumed stream emits a fresh event ID and a notification,
                // resetting consecutive non-progressing attempts, without ever
                // sending the response.
                let getNumber = await requests.gets.count
                return sse("id: g\(getNumber)\nretry: 10\ndata: \(log)\n\n")
            }

            try await transport.connect()
            try await transport.send(request)

            let delivered = try await messages(transport, totalCap + 1)
            await transport.disconnect()

            #expect(await requests.gets.count == totalCap)
            #expect(Array(delivered.prefix(totalCap)) == Array(repeating: log, count: totalCap))
            let lastMessage = try #require(delivered.last)
            let error = try JSONSerialization.jsonObject(with: Data(lastMessage.utf8)) as? [String: Any]
            #expect(error?["id"] as? String == "r1")
            #expect((error?["error"] as? [String: Any])?["code"] as? Int == -32603)
            #expect(lastMessage.contains("could not be resumed"))

            let warning = try #require(logHandler.entries.first { $0.message == Self.totalCapWarning })
            #expect(warning.metadata["requestID"] == .string("r1"))
            #expect(warning.metadata["totalAttempts"] == .string("\(totalCap)"))
            #expect(warning.metadata["maxTotalResumptions"] == .string("\(totalCap)"))
        }

        @Test("Server HTTP 400 refusal on final allowed resumption attempt does not log total cap warning", .timeLimit(.minutes(2)))
        func refusalOnFinalResumptionAttemptDoesNotLogTotalCapWarning() async throws {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "test.sse.hardening", factory: { _ in logHandler })
            let (transport, key) = makeTransport(opensStandaloneStream: false, logger: logger)
            let totalCap = 3
            await transport.setResumptionLimits(maxTotal: totalCap)
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: e0\nretry: 10\ndata: \n\n")
                }
                let getNumber = await requests.gets.count
                if getNumber == totalCap {
                    return sse("", status: 400)
                }
                return sse("id: g\(getNumber)\nretry: 10\ndata: \(log)\n\n")
            }

            try await transport.connect()
            try await transport.send(request)

            // (totalCap - 1) notifications from progressing GETs + 1 stream-loss error.
            let delivered = try await messages(transport, totalCap)
            await transport.disconnect()

            #expect(await requests.gets.count == totalCap)
            let lastMessage = try #require(delivered.last)
            #expect(lastMessage.contains("could not be resumed"))
            #expect(
                logHandler.entries.contains {
                    $0.message == "The server refused to resume a response stream"
                        && $0.metadata["status"] == .string("400")
                })
            #expect(!logHandler.messages.contains(Self.totalCapWarning))
        }

        @Test("Bounded seenEventIDs still detects recent replays as non-progressing after eviction", .timeLimit(.minutes(2)))
        func boundedSeenEventIDsDetectsRecentReplays() async throws {
            let logHandler = CapturingLogHandler()
            let logger = Logger(label: "test.sse.hardening", factory: { _ in logHandler })
            let (transport, key) = makeTransport(opensStandaloneStream: false, logger: logger)
            await transport.setResumptionLimits(maxTotal: 50, maxSeenEventIDs: 3)
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: e0\nretry: 10\ndata: \n\n")
                }
                let getNumber = await requests.gets.count
                if getNumber == 1 {
                    // Deliver 4 distinct IDs into a 3-slot set: e0 and e1 are evicted,
                    // while e2, e3, e4 remain retained.
                    return sse(
                        "id: e1\nretry: 10\ndata: \(log)\n\n"
                            + "id: e2\ndata: \(log)\n\n"
                            + "id: e3\ndata: \(log)\n\n"
                            + "id: e4\ndata: \(log)\n\n")
                }
                // Replay recent retained IDs: must count as non-progressing so the
                // consecutive limit terminates the stream well before maxTotal (50).
                return sse("id: e3\nretry: 10\ndata: \(log)\n\nid: e4\ndata: \(log)\n\n")
            }

            try await transport.connect()
            try await transport.send(request)

            var failure: String?
            for try await data in await transport.receive() {
                let text = String(decoding: data, as: UTF8.self)
                if text.contains("could not be resumed") {
                    failure = text
                    break
                }
            }
            await transport.disconnect()

            #expect(failure != nil)
            // 1 progressing GET + maxStreamResumptions non-progressing replay GETs.
            #expect(await requests.gets.count == 1 + HTTPClientTransport.maxStreamResumptions)
            #expect(!logHandler.messages.contains(Self.totalCapWarning))
        }

        @Test("Total resumption cap stops servers cycling more IDs than maxSeenEventIDs", .timeLimit(.minutes(2)))
        func totalResumptionCapStopsIDCyclePastEvictionWindow() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: false)
            // A 3-ID cycle against an unbounded set would stop at 3 + maxStreamResumptions (13);
            // setting totalCap = 15 (> 13) proves BoundedEventIDSet actually evicted old IDs
            // while maxTotalStreamResumptions still terminated the loop deterministically.
            let totalCap = HTTPClientTransport.maxStreamResumptions + 5
            await transport.setResumptionLimits(maxTotal: totalCap, maxSeenEventIDs: 2)
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: seed\nretry: 10\ndata: \n\n")
                }
                // Cycle through 3 IDs > maxSeenEventIDs (2) so each ID was evicted
                // before it repeats; maxTotalStreamResumptions must still bound it.
                let getNumber = await requests.gets.count
                let cyclicID = "cycle-\(getNumber % 3)"
                return sse("id: \(cyclicID)\nretry: 10\ndata: \(log)\n\n")
            }

            try await transport.connect()
            try await transport.send(request)

            let delivered = try await messages(transport, totalCap + 1)
            await transport.disconnect()

            #expect(await requests.gets.count == totalCap)
            let lastMessage = try #require(delivered.last)
            #expect(lastMessage.contains("could not be resumed"))
        }

        @Test(
            "Resumed stream with multiple events sharing an unchanged lastEventID preserves progress and replay semantics",
            .timeLimit(.minutes(2))
        )
        func resumedStreamWithUnchangedLastEventIDPreservesProgressAndReplaySemantics() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: false)
            await transport.setResumptionLimits(maxTotal: 50)
            let requests = SSEHardeningRequests()

            await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    return sse("id: e0\nretry: 10\ndata: \n\n")
                }
                let getNumber = await requests.gets.count
                switch getNumber {
                case 1:
                    // New ID e1 followed by events that omit id: or repeat id: e1.
                    // Counts as progressing once (resets consecutive attempts).
                    return sse(
                        "id: e1\nretry: 10\ndata: \(log)\n\n"
                            + "data: \(log)\n\n"
                            + "id: e1\ndata: \(log)\n\n")
                case 2:
                    // Only events sharing the already-seen e1: must not count as progress.
                    return sse("data: \(log)\n\nid: e1\ndata: \(log)\n\n")
                case 3:
                    // First event reuses seen e1, then transitions to new e2 followed by
                    // omitted and repeated e2 events: must invalidate cached digest and
                    // reset consecutive attempts.
                    return sse(
                        "data: \(log)\n\n"
                            + "id: e2\ndata: \(log)\n\n"
                            + "data: \(log)\n\n"
                            + "id: e2\ndata: \(log)\n\n")
                default:
                    // Repeated/omitted events under seen e2: must not count as progress,
                    // terminating at maxStreamResumptions consecutive non-progressing GETs.
                    return sse("data: \(log)\n\nid: e2\ndata: \(log)\n\n")
                }
            }

            try await transport.connect()
            try await transport.send(request)

            var deliveredLogs = 0
            var failure: String?
            for try await data in await transport.receive() {
                let text = String(decoding: data, as: UTF8.self)
                if text.contains("could not be resumed") {
                    failure = text
                    break
                }
                if text == log {
                    deliveredLogs += 1
                }
            }
            await transport.disconnect()

            #expect(failure != nil)
            let gets = await requests.gets
            // GET #1 (progress), GET #2 (non-progress), GET #3 (progress, resets count),
            // then maxStreamResumptions consecutive non-progressing GETs under seen e2.
            #expect(gets.count == 3 + HTTPClientTransport.maxStreamResumptions)
            #expect(gets[0].value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "e0")
            #expect(gets[1].value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "e1")
            #expect(gets[2].value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "e1")
            #expect(gets[3].value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "e2")
            // 3 logs on GET #1 + 2 on GET #2 + 4 on GET #3 + 2 on each subsequent GET.
            #expect(deliveredLogs == 3 + 2 + 4 + 2 * HTTPClientTransport.maxStreamResumptions)
        }

        @Test(
            "Resumed event-ID digest cache handles empty id resets and byte-distinct canonical Unicode forms",
            .timeLimit(.minutes(2))
        )
        func resumedEventIDCacheHandlesEmptyResetAndCanonicalUnicode() async throws {
            // Part 1: Empty `id:` clears lastEventID and its cached digest; a subsequent new ID
            // re-hashes accurately, and ending a stream after empty `id:` stops further resumptions.
            do {
                let (transport, key) = makeTransport(opensStandaloneStream: false)
                await transport.setResumptionLimits(maxTotal: 50)
                let requests = SSEHardeningRequests()

                await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                    await requests.append(request)
                    if request.httpMethod == "POST" {
                        return sse("id: e0\nretry: 10\ndata: \n\n")
                    }
                    let getNumber = await requests.gets.count
                    switch getNumber {
                    case 1:
                        return sse(
                            "id: e1\nretry: 10\ndata: \(log)\n\n"
                                + "id:\ndata: \(log)\n\n"
                                + "id: e2\ndata: \(log)\n\n")
                    default:
                        return sse("id:\ndata: \(log)\n\n")
                    }
                }

                try await transport.connect()
                try await transport.send(request)

                var deliveredLogs = 0
                var failure: String?
                for try await data in await transport.receive() {
                    let text = String(decoding: data, as: UTF8.self)
                    if text.contains("could not be resumed") {
                        failure = text
                        break
                    }
                    if text == log {
                        deliveredLogs += 1
                    }
                }
                await transport.disconnect()

                #expect(failure != nil)
                let gets = await requests.gets
                #expect(gets.count == 2)
                #expect(gets[0].value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "e0")
                #expect(gets[1].value(forHTTPHeaderField: HTTPHeaderName.lastEventID) == "e2")
                #expect(deliveredLogs == 4)
            }

            // Part 2: Switching directly from NFC ("\u{00E9}") to canonically equivalent but
            // byte-distinct NFD ("e\u{0301}") must invalidate the cached UTF-8 digest and count
            // as progress (resetting consecutive non-progressing attempts).
            do {
                let nfc = "\u{00E9}"
                let nfd = "e\u{0301}"
                #expect(nfc == nfd)
                #expect(!nfc.utf8.elementsEqual(nfd.utf8))

                let (transport, key) = makeTransport(opensStandaloneStream: false)
                await transport.setResumptionLimits(maxTotal: 50)
                let requests = SSEHardeningRequests()

                await IsolatedMockURLProtocol.setHandler(key: key) { [log] request in
                    await requests.append(request)
                    if request.httpMethod == "POST" {
                        return sse("id: e0\nretry: 10\ndata: \n\n")
                    }
                    let getNumber = await requests.gets.count
                    switch getNumber {
                    case 1:
                        // Seed NFC in seenEventIDs, then return lastEventID to ASCII "e0" for the next header.
                        return sse("id: \(nfc)\nretry: 10\ndata: \(log)\n\nid: e0\ndata:\n\n")
                    case 2:
                        // Re-establish cached digest for already-seen NFC, then transition immediately
                        // to NFD; only raw UTF-8 invalidation treats NFD as new progress.
                        return sse(
                            "id: \(nfc)\ndata: \(log)\n\n"
                                + "id: \(nfd)\ndata: \(log)\n\n"
                                + "id: e0\ndata:\n\n")
                    default:
                        // Both NFC and NFD are now seen; no further progress.
                        return sse(
                            "id: \(nfc)\ndata: \(log)\n\n"
                                + "id: \(nfd)\ndata: \(log)\n\n"
                                + "id: e0\ndata:\n\n")
                    }
                }

                try await transport.connect()
                try await transport.send(request)

                var deliveredLogs = 0
                var failure: String?
                for try await data in await transport.receive() {
                    let text = String(decoding: data, as: UTF8.self)
                    if text.contains("could not be resumed") {
                        failure = text
                        break
                    }
                    if text == log {
                        deliveredLogs += 1
                    }
                }
                await transport.disconnect()

                #expect(failure != nil)
                let gets = await requests.gets
                // GET #1 progressed (NFC), GET #2 progressed (NFC -> NFD invalidated cached digest),
                // then maxStreamResumptions consecutive non-progressing GETs.
                #expect(gets.count == 2 + HTTPClientTransport.maxStreamResumptions)
                #expect(deliveredLogs == 1 + 2 + 2 * HTTPClientTransport.maxStreamResumptions)
            }
        }
    }

#endif
#endif
