import Foundation
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Network)
    import Network
#endif

@Suite("Response body")
struct ResponseBodyTests {
    /// Serves a 200 body in the chunks its script lists, then ends it or
    /// fails it.
    private final class ChunkScriptURLProtocol: URLProtocol {
        struct Script: Sendable {
            var chunks: [Int] = []
            var rawChunks: [Data]? = nil
            var failAtEnd = false
        }

        private static let scripts = Mutex<[String: Script]>([:])

        static func url(_ script: Script) -> URL {
            let key = UUID().uuidString
            scripts.withLock { $0[key] = script }
            return URL(string: "http://localhost/\(key)")!
        }

        /// Long enough for the longest body the tests serve.
        private static let pattern = Data((0..<((1 << 20) + 4)).map { UInt8(truncatingIfNeeded: $0 % 251) })

        /// The bytes of the body from `offset`: a pattern, so a byte read
        /// twice or out of order shows.
        static func bytes(_ offset: Int, _ count: Int) -> Data {
            Data(pattern[offset..<(offset + count)])
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let url = request.url!
            let script = Self.scripts.withLock { $0.removeValue(forKey: url.lastPathComponent) }!
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let rawChunks = script.rawChunks {
                for chunk in rawChunks {
                    client?.urlProtocol(self, didLoad: chunk)
                }
            } else {
                var offset = 0
                for count in script.chunks {
                    client?.urlProtocol(self, didLoad: Self.bytes(offset, count))
                    offset += count
                }
            }
            if script.failAtEnd {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        override func stopLoading() {}
    }

    private func withScriptedBody<T>(
        _ script: ChunkScriptURLProtocol.Script, _ body: (ResponseBody) async throws -> T
    ) async throws -> T {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkScriptURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let streaming = StreamingSession(configuration: configuration)
        defer { streaming.invalidate(along: session) }
        let (responseBody, _) = try await session.responseBody(
            for: URLRequest(url: ChunkScriptURLProtocol.url(script)), streaming: streaming)
        return try await body(responseBody)
    }

    @Test("collect(limit:) returns the first min(length, limit) bytes in order")
    func collectLimits() async throws {
        let mib = 1 << 20
        let cases: [([Int], [Int])] = [
            ([5, 5, 5], Array(0...16) + [.max]),
            ([mib], [1, 10, (16 << 10) - 1, 16 << 10, (16 << 10) + 1, mib - 1, mib, mib + 1, .max]),
            ([mib, 3], [mib - 1, mib, mib + 1, mib + 2, mib + 3, mib + 4]),
            ([], [0, 1, .max]),
            ([1, 1, 1, 1], [1, 2, 3, 4, 5]),
            ([5, 0, 5], [0, 5, 6, 10, 11]),
        ]
        for (chunks, limits) in cases {
            let length = chunks.reduce(0, +)
            for limit in limits {
                let data = try await withScriptedBody(.init(chunks: chunks)) { try await $0.collect(limit: limit) }
                let expected = ChunkScriptURLProtocol.bytes(0, min(length, limit))
                #expect(
                    data == expected,
                    "chunks \(chunks) limit \(limit): got \(data.count) bytes, want \(expected.count)")
            }
        }
    }

    @Test("collect(limit:) throws when the body fails before the limit")
    func collectFailure() async throws {
        await #expect(throws: (any Error).self) {
            _ = try await withScriptedBody(.init(chunks: [5, 5], failAtEnd: true)) { try await $0.collect() }
        }
        await #expect(throws: (any Error).self) {
            _ = try await withScriptedBody(.init(chunks: [5, 5], failAtEnd: true)) {
                try await $0.collect(limit: 11)
            }
        }
        #if canImport(FoundationNetworking)
            // Apple's `URLSession` can deliver the task's error ahead of buffered
            // bytes, so only here does a limit reached first always return.
            for limit in [7, 10] {
                let data = try await withScriptedBody(.init(chunks: [5, 5], failAtEnd: true)) {
                    try await $0.collect(limit: limit)
                }
                #expect(data == ChunkScriptURLProtocol.bytes(0, limit))
            }
        #endif
    }

    @Test("Bytes read one at a time match the body")
    func byteIteration() async throws {
        let data = try await withScriptedBody(.init(chunks: [3, 0, 4, 1])) { body in
            var out = Data()
            for try await byte in body { out.append(byte) }
            return out
        }
        #expect(data == ChunkScriptURLProtocol.bytes(0, 8))
    }

    @Test("next() and nextChunk() mixed read every byte once, in order")
    func mixedReads() async throws {
        let reads: [Data?] = try await withScriptedBody(.init(chunks: [5, 5, 5])) { body in
            var iterator = body.makeAsyncIterator()
            var reads: [Data?] = []
            reads.append(try await iterator.next().map { Data([$0]) })
            reads.append(try await iterator.nextChunk().map { Data($0) })
            reads.append(try await iterator.next().map { Data([$0]) })
            reads.append(try await iterator.next().map { Data([$0]) })
            reads.append(try await iterator.nextChunk().map { Data($0) })
            reads.append(try await iterator.nextChunk().map { Data($0) })
            reads.append(try await iterator.nextChunk().map { Data($0) })
            reads.append(try await iterator.next().map { Data([$0]) })
            return reads
        }
        let bytes = { ChunkScriptURLProtocol.bytes($0, $1) }
        #if canImport(FoundationNetworking)
            let expected: [Data?] = [
                bytes(0, 1), bytes(1, 4), bytes(5, 1), bytes(6, 1), bytes(7, 3), bytes(10, 5), nil, nil,
            ]
            #expect(reads == expected)
        #else
            // Apple's `URLSession` may coalesce contiguous `URLProtocol` `didLoad` chunks;
            // verify every byte is read once in order and ends with `nil`.
            let combined = reads.compactMap { $0 }.reduce(into: Data()) { $0.append($1) }
            #expect(combined == bytes(0, 15))
            #expect(reads.last == .some(nil))
        #endif
    }

    @Test("Streaming >512 KiB with slow reader completes without stalling under backpressure")
    func backpressureLargeStream() async throws {
        // 16 chunks of 48 KiB = 768 KiB (> 256 KiB Backpressure.highWaterMark)
        let chunks = Array(repeating: 48 << 10, count: 16)
        let totalBytes = chunks.reduce(0, +)
        let received = try await withScriptedBody(.init(chunks: chunks)) { body in
            var out = Data()
            out.reserveCapacity(totalBytes)
            var iterator = body.makeAsyncIterator()
            while let chunk = try await iterator.nextChunk() {
                out.append(chunk)
                await Task.yield()
            }
            return out
        }
        #expect(received == ChunkScriptURLProtocol.bytes(0, totalBytes))
    }

    @Test("Backpressure suspends at highWaterMark, resumes below lowWaterMark, and stops after completion/cancel")
    func backpressureWatermarks() {
        struct Counts {
            var suspends = 0
            var resumes = 0
            var cancels = 0
        }
        let counts = Mutex(Counts())
        let bp = ResponseBody.Backpressure(
            onSuspend: { counts.withLock { $0.suspends += 1 } },
            onResume: { counts.withLock { $0.resumes += 1 } },
            onCancel: { counts.withLock { $0.cancels += 1 } })

        let high = ResponseBody.Backpressure.highWaterMark
        let low = ResponseBody.Backpressure.lowWaterMark

        // Below highWaterMark: no suspend
        bp.didBuffer(high - 1)
        #expect(counts.withLock { ($0.suspends, $0.resumes) } == (0, 0))

        // Reaching highWaterMark: suspends once; additional buffers while suspended do not re-suspend
        bp.didBuffer(1)
        bp.didBuffer(64 << 10)
        #expect(counts.withLock { ($0.suspends, $0.resumes) } == (1, 0))

        // Draining down to exactly lowWaterMark keeps the task suspended
        let buffered = high + (64 << 10)
        bp.didConsume(buffered - low)
        #expect(counts.withLock { ($0.suspends, $0.resumes) } == (1, 0))

        // Dropping strictly below lowWaterMark resumes once; further consumes do not re-resume
        bp.didConsume(1)
        bp.didConsume(low)
        #expect(counts.withLock { ($0.suspends, $0.resumes) } == (1, 1))

        // Second cycle works identically
        bp.didBuffer(high)
        #expect(counts.withLock { ($0.suspends, $0.resumes) } == (2, 1))

        // markCompleted suppresses later resumes and suspends
        bp.markCompleted()
        bp.didConsume(high)
        bp.didBuffer(high)
        #expect(counts.withLock { ($0.suspends, $0.resumes, $0.cancels) } == (2, 1, 0))

        // cancel() invokes onCancel and suppresses later transitions
        bp.cancel()
        bp.didBuffer(high)
        bp.didConsume(high)
        #expect(counts.withLock { ($0.suspends, $0.resumes, $0.cancels) } == (2, 1, 1))
    }

    @Test("ChunkedServerSentEvents delivers valid events before throwing a later error in the same chunk")
    func chunkedSSEPreservesEventsBeforeError() async throws {
        var combined = Data("id: 1\ndata: {\"ok\":true}\n\n".utf8)
        combined.append(contentsOf: "data: ".utf8)
        combined.append(Data(repeating: UInt8(ascii: "a"), count: ServerSentEventParser.maxLineLength + 16))
        combined.append(UInt8(ascii: "\n"))

        try await withScriptedBody(.init(rawChunks: [combined])) { body in
            var iterator = body.serverSentEvents.makeAsyncIterator()
            let first = try await iterator.next()
            #expect(first == ServerSentEvent(id: "1", data: "{\"ok\":true}"))
            await #expect(throws: ServerSentEventParser.LineTooLong.self) {
                _ = try await iterator.next()
            }
        }
    }

    @Test("Dropping an unconsumed ResponseBody cancels its backpressure/task on Owner deinit")
    func ownerDeinitCancelsUnconsumedBody() {
        let cancelled = Mutex(0)
        let suspended = Mutex(0)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let task = session.dataTask(with: URL(string: "http://127.0.0.1/unused")!)
            let (chunks, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let bp = ResponseBody.Backpressure(
                onSuspend: { suspended.withLock { $0 += 1 } },
                onResume: {},
                onCancel: {
                    cancelled.withLock { $0 += 1 }
                    task.cancel()
                })
            // Simulate a backpressure-suspended response whose ResponseBody is dropped unread.
            bp.didBuffer(ResponseBody.Backpressure.highWaterMark)
            #expect(suspended.withLock { $0 } == 1)
            let body = ResponseBody(
                chunks: chunks,
                task: task,
                cancellation: ResponseBody.Cancellation(),
                backpressure: bp)
            _ = body
            continuation.finish()
        }
        #expect(cancelled.withLock { $0 } == 1)
    }

    #if canImport(Network)
        @Test("Loopback POST >1 MiB with slow reader exercises production Backpressure suspend/resume", .timeLimit(.minutes(2)))
        func loopbackPostBackpressureSlowReader() async throws {
            let totalBytes = 1 << 20 // 1 MiB (4x Backpressure.highWaterMark)
            let expectedBody = ChunkScriptURLProtocol.bytes(0, totalBytes)
            let requestBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
            let queue = DispatchQueue(label: "test.responsebody.backpressure")
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: params)
            let postCount = Mutex(0)
            let receivedRequestBody = Mutex(Data())
            let acceptedConnections = Mutex<[NWConnection]>([])
            let headerTerminator = Data("\r\n\r\n".utf8)

            listener.newConnectionHandler = { conn in
                acceptedConnections.withLock { $0.append(conn) }
                conn.start(queue: queue)
                @Sendable func readRequest(_ accumulated: Data) {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                        if error != nil {
                            conn.cancel()
                            return
                        }
                        var buf = accumulated
                        if let data { buf.append(data) }
                        if let headerEnd = buf.range(of: headerTerminator) {
                            let headerText = String(decoding: buf[..<headerEnd.lowerBound], as: UTF8.self)
                            let contentLength = headerText
                                .split(separator: "\r\n")
                                .compactMap { line -> Int? in
                                    guard let colon = line.firstIndex(of: ":") else { return nil }
                                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                                    guard name == "content-length" else { return nil }
                                    return Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                                }
                                .first ?? 0
                            let bodyStart = headerEnd.upperBound
                            let expectedTotal = bodyStart + contentLength
                            if buf.count >= expectedTotal {
                                receivedRequestBody.withLock { $0 = Data(buf[bodyStart..<expectedTotal]) }
                                postCount.withLock { $0 += 1 }
                                let header = Data(
                                    "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(totalBytes)\r\nConnection: close\r\n\r\n"
                                        .utf8)
                                conn.send(content: header, completion: .contentProcessed { error in
                                    if error != nil {
                                        conn.cancel()
                                        return
                                    }
                                    @Sendable func sendNext(offset: Int) {
                                        guard offset < totalBytes else {
                                            conn.send(
                                                content: nil,
                                                contentContext: .finalMessage,
                                                isComplete: true,
                                                completion: .contentProcessed { _ in })
                                            return
                                        }
                                        let end = min(offset + 32768, totalBytes)
                                        let slice = expectedBody[offset..<end]
                                        conn.send(content: slice, completion: .contentProcessed { error in
                                            if error != nil {
                                                conn.cancel()
                                                return
                                            }
                                            sendNext(offset: end)
                                        })
                                    }
                                    sendNext(offset: 0)
                                })
                                return
                            }
                        }
                        if isComplete {
                            conn.cancel()
                            return
                        }
                        readRequest(buf)
                    }
                }
                readRequest(Data())
            }

            let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { cont in
                let resumed = Mutex(false)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if let p = listener.port, resumed.withLock({ let was = $0; $0 = true; return !was }) {
                            cont.resume(returning: p)
                        }
                    case .failed(let err):
                        if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                            cont.resume(throwing: err)
                        }
                    case .cancelled:
                        if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                            cont.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
            }
            defer {
                listener.cancel()
                for conn in acceptedConnections.withLock({ $0 }) { conn.cancel() }
            }

            let configuration = URLSessionConfiguration.ephemeral
            let session = URLSession(configuration: configuration)
            let streaming = StreamingSession(configuration: configuration)
            defer { streaming.invalidate(along: session) }

            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
            request.httpMethod = "POST"
            request.httpBody = requestBody

            let (body, response) = try await session.responseBody(for: request, streaming: streaming)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let backpressure = try #require(body.backpressure)

            // Wait until URLSession buffers past highWaterMark and Backpressure suspends the task,
            // proving didBuffer() actually engaged before the reader starts draining.
            let suspendDeadline = ContinuousClock.now + .seconds(30)
            while backpressure.stats.suspends == 0 && ContinuousClock.now < suspendDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(backpressure.stats.suspends >= 1)

            var received = Data()
            received.reserveCapacity(totalBytes)
            var iterator = body.makeAsyncIterator()
            while let chunk = try await iterator.nextChunk() {
                received.append(chunk)
            }

            #expect(backpressure.stats.resumes >= 1)
            #expect(postCount.withLock { $0 } == 1)
            #expect(receivedRequestBody.withLock { $0 } == requestBody)
            #expect(received == expectedBody)
        }
    #endif
}
