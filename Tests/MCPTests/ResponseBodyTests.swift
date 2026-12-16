import Dispatch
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

        // markCompleted suppresses later resumes, suspends, and cancels
        bp.markCompleted()
        bp.didConsume(high)
        bp.didBuffer(high)
        bp.cancel()
        #expect(counts.withLock { ($0.suspends, $0.resumes, $0.cancels) } == (2, 1, 0))

        // On an active Backpressure, cancel() invokes onCancel once and suppresses later transitions
        let cancelCounts = Mutex<(suspends: Int, resumes: Int, cancels: Int)>((0, 0, 0))
        let activeBP = ResponseBody.Backpressure(
            onSuspend: { cancelCounts.withLock { $0.suspends += 1 } },
            onResume: { cancelCounts.withLock { $0.resumes += 1 } },
            onCancel: { cancelCounts.withLock { $0.cancels += 1 } }
        )
        activeBP.didBuffer(high)
        activeBP.cancel()
        activeBP.cancel()
        activeBP.didBuffer(high)
        activeBP.didConsume(high)
        #expect(cancelCounts.withLock { ($0.suspends, $0.resumes, $0.cancels) } == (1, 0, 1))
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

    // MARK: - Backpressure Lock Safety, Owner Completion Guard & StreamingSessionDelegate

    /// A `URLProtocol` that holds a request open until cancelled, and invokes a
    /// registered callback synchronously inside `stopLoading()` (to exercise
    /// reentrant `Backpressure` calls and track cancel counts).
    private final class CancelProbeURLProtocol: URLProtocol {
        struct Probe: Sendable {
            var completeImmediately = false
            var chunks: [Data] = []
            var failAtEnd = false
            var onStart: (@Sendable () -> Void)? = nil
            var onStop: (@Sendable () -> Void)? = nil
        }

        private static let probes = Mutex<[String: Probe]>([:])
        private let activeKey = Mutex<String?>(nil)
        private let stop = URLProtocolStop()

        static func url(_ probe: Probe) -> (url: URL, key: String) {
            let key = UUID().uuidString
            probes.withLock { $0[key] = probe }
            return (URL(string: "http://localhost/\(key)")!, key)
        }

        static func removeProbe(forKey key: String) {
            _ = probes.withLock { $0.removeValue(forKey: key) }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else { return }
            let key = url.lastPathComponent
            activeKey.withLock { $0 = key }
            let probe = Self.probes.withLock { $0[key] }
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"])!
            stop.ifLoading(self) { [self] in
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                probe?.onStart?()
            }
            if let probe, !probe.chunks.isEmpty {
                for chunk in probe.chunks {
                    stop.ifLoading(self) { [self] in
                        client?.urlProtocol(self, didLoad: chunk)
                    }
                }
                if probe.failAtEnd {
                    stop.ifLoading(self) { [self] in
                        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }
                } else if probe.completeImmediately {
                    stop.ifLoading(self) { [self] in
                        client?.urlProtocolDidFinishLoading(self)
                    }
                }
            } else if probe?.completeImmediately == true {
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didLoad: Data("ok".utf8))
                }
                stop.ifLoading(self) { [self] in
                    client?.urlProtocolDidFinishLoading(self)
                }
            }
        }

        override func stopLoading() {
            stop.stop()
            guard let key = activeKey.withLock({ $0 }) else { return }
            let onStop = Self.probes.withLock { $0[key]?.onStop }
            onStop?()
        }
    }

    @Test("Backpressure callbacks synchronously re-entering all operations never deadlock and cancel once", .timeLimit(.minutes(2)))
    func testBackpressureSynchronousReentrancyDoesNotDeadlock() {
        let chunk = ResponseBody.Backpressure.highWaterMark

        final class ReentrancyHarness: Sendable {
            private struct State {
                var bp: ResponseBody.Backpressure?
                var suspendCount = 0
                var resumeCount = 0
                var cancelCount = 0
            }
            private let state = Mutex(State())

            func setBackpressure(_ bp: ResponseBody.Backpressure) {
                state.withLock { $0.bp = bp }
            }

            func recordSuspend() -> (bp: ResponseBody.Backpressure?, count: Int) {
                state.withLock { s in
                    s.suspendCount += 1
                    return (s.bp, s.suspendCount)
                }
            }

            func recordResume() -> (bp: ResponseBody.Backpressure?, count: Int) {
                state.withLock { s in
                    s.resumeCount += 1
                    return (s.bp, s.resumeCount)
                }
            }

            func recordCancel() -> (bp: ResponseBody.Backpressure?, count: Int) {
                state.withLock { s in
                    s.cancelCount += 1
                    return (s.bp, s.cancelCount)
                }
            }

            var counts: (suspend: Int, resume: Int, cancel: Int) {
                state.withLock { ($0.suspendCount, $0.resumeCount, $0.cancelCount) }
            }
        }

        let harness = ReentrancyHarness()
        let bp = ResponseBody.Backpressure(
            onSuspend: {
                let (bp, count) = harness.recordSuspend()
                guard let bp, count == 1 else { return }
                // Synchronously drain below lowWaterMark while inside onSuspend;
                // reconcile() must pick up wantSuspended == false after onSuspend returns.
                bp.didConsume(chunk)
            },
            onResume: {
                let (bp, count) = harness.recordResume()
                guard let bp, count == 1 else { return }
                // Synchronously re-enter didBuffer and cancel from inside onResume.
                bp.didBuffer(chunk)
                bp.cancel()
            },
            onCancel: {
                let (bp, _) = harness.recordCancel()
                guard let bp else { return }
                // Synchronously re-enter every Backpressure entry point on the calling thread.
                bp.didBuffer(chunk)
                bp.didConsume(chunk)
                bp.markCompleted()
                bp.cancel()
            }
        )
        harness.setBackpressure(bp)

        bp.didBuffer(chunk)
        bp.cancel()

        let counts = harness.counts
        #expect(counts.suspend == 1)
        #expect(counts.resume == 1)
        #expect(counts.cancel == 1)
    }

    @Test("Backpressure hands off didConsume during in-flight onSuspend with zero overlap and strict alternation", .timeLimit(.minutes(2)))
    func testBackpressureReconcileHandoffZeroOverlapAndAlternation() async throws {
        enum Transition: Equatable, Sendable {
            case suspendStart
            case suspendEnd
            case resumeStart
            case resumeEnd
        }

        final class HandoffTrace: Sendable {
            private struct State {
                var events: [Transition] = []
                var inCallback = false
                var sawOverlap = false
                var allWaitsSucceeded = true
                var consumeRanWhileSuspendedOnly = true
            }

            private let state = Mutex(State())
            let enteredSuspend = DispatchSemaphore(value: 0)
            let releaseSuspend = DispatchSemaphore(value: 0)
            let finishedResume = DispatchSemaphore(value: 0)

            func begin(_ event: Transition) {
                state.withLock { s in
                    if s.inCallback { s.sawOverlap = true }
                    s.inCallback = true
                    s.events.append(event)
                }
            }

            func end(_ event: Transition) {
                state.withLock { s in
                    s.inCallback = false
                    s.events.append(event)
                }
            }

            @discardableResult
            func recordWait(_ result: DispatchTimeoutResult) -> Bool {
                guard result == .success else {
                    state.withLock { $0.allWaitsSucceeded = false }
                    return false
                }
                return true
            }

            func checkConsumedBeforeResume(expectedCount: Int) {
                state.withLock { s in
                    if s.events.count != expectedCount || s.events.last != .suspendStart {
                        s.consumeRanWhileSuspendedOnly = false
                    }
                }
            }

            func snapshot() -> (
                events: [Transition], sawOverlap: Bool, allWaitsSucceeded: Bool,
                consumeRanWhileSuspendedOnly: Bool
            ) {
                state.withLock {
                    ($0.events, $0.sawOverlap, $0.allWaitsSucceeded, $0.consumeRanWhileSuspendedOnly)
                }
            }
        }

        let rounds = 3
        let chunk = ResponseBody.Backpressure.highWaterMark
        let trace = HandoffTrace()
        let bp = ResponseBody.Backpressure(
            onSuspend: {
                trace.begin(.suspendStart)
                trace.enteredSuspend.signal()
                trace.recordWait(trace.releaseSuspend.wait(timeout: .now() + .seconds(30)))
                trace.end(.suspendEnd)
            },
            onResume: {
                trace.begin(.resumeStart)
                trace.end(.resumeEnd)
                trace.finishedResume.signal()
            },
            onCancel: {}
        )

        // Run blocking semaphore synchronization on dedicated OS threads so neither Swift's
        // cooperative pool nor libdispatch worker queues ever block (compatible with Linux
        // and LIBDISPATCH_COOPERATIVE_POOL_STRICT=1).
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await offThreadPool {
                    for _ in 0..<rounds {
                        bp.didBuffer(chunk)
                    }
                }
            }

            group.addTask {
                try await offThreadPool {
                    defer {
                        for _ in 0..<rounds {
                            trace.releaseSuspend.signal()
                        }
                    }
                    for round in 0..<rounds {
                        guard trace.recordWait(trace.enteredSuspend.wait(timeout: .now() + .seconds(30))) else {
                            break
                        }
                        bp.didConsume(chunk)
                        // didConsume must hand off resume to reconcile() rather than calling onResume concurrently.
                        trace.checkConsumedBeforeResume(expectedCount: round * 4 + 1)
                        trace.releaseSuspend.signal()
                        guard trace.recordWait(trace.finishedResume.wait(timeout: .now() + .seconds(30))) else {
                            break
                        }
                    }
                }
            }

            try await group.waitForAll()
        }

        let result = trace.snapshot()
        let expected: [Transition] = (0..<rounds).flatMap { _ in
            [Transition.suspendStart, .suspendEnd, .resumeStart, .resumeEnd]
        }
        #expect(result.allWaitsSucceeded)
        #expect(!result.sawOverlap)
        #expect(result.consumeRanWhileSuspendedOnly)
        #expect(result.events == expected)
    }

    @Test("Backpressure suppresses stray onResume when markCompleted runs during in-flight onSuspend", .timeLimit(.minutes(2)))
    func testBackpressureMarkCompletedDuringInFlightSuspendSuppressesResume() async throws {
        enum Transition: Equatable, Sendable {
            case suspendStart
            case suspendEnd
            case resumeStart
            case resumeEnd
        }

        final class CompletionTrace: Sendable {
            private struct State {
                var events: [Transition] = []
                var inCallback = false
                var sawOverlap = false
                var allWaitsSucceeded = true
            }

            private let state = Mutex(State())
            let enteredSuspend = DispatchSemaphore(value: 0)
            let releaseSuspend = DispatchSemaphore(value: 0)
            let producerDone = DispatchSemaphore(value: 0)

            func begin(_ event: Transition) {
                state.withLock { s in
                    if s.inCallback { s.sawOverlap = true }
                    s.inCallback = true
                    s.events.append(event)
                }
            }

            func end(_ event: Transition) {
                state.withLock { s in
                    s.inCallback = false
                    s.events.append(event)
                }
            }

            @discardableResult
            func recordWait(_ result: DispatchTimeoutResult) -> Bool {
                guard result == .success else {
                    state.withLock { $0.allWaitsSucceeded = false }
                    return false
                }
                return true
            }

            func snapshot() -> (events: [Transition], sawOverlap: Bool, allWaitsSucceeded: Bool) {
                state.withLock { ($0.events, $0.sawOverlap, $0.allWaitsSucceeded) }
            }
        }

        let chunk = ResponseBody.Backpressure.highWaterMark
        let trace = CompletionTrace()
        let bp = ResponseBody.Backpressure(
            onSuspend: {
                trace.begin(.suspendStart)
                trace.enteredSuspend.signal()
                trace.recordWait(trace.releaseSuspend.wait(timeout: .now() + .seconds(30)))
                trace.end(.suspendEnd)
            },
            onResume: {
                trace.begin(.resumeStart)
                trace.end(.resumeEnd)
            },
            onCancel: {}
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await offThreadPool {
                    defer { trace.producerDone.signal() }
                    bp.didBuffer(chunk)
                }
            }

            group.addTask {
                try await offThreadPool {
                    defer { trace.releaseSuspend.signal() }
                    guard trace.recordWait(trace.enteredSuspend.wait(timeout: .now() + .seconds(30))) else {
                        return
                    }
                    // Flip wantSuspended to false and mark completed before onSuspend returns.
                    bp.didConsume(chunk)
                    bp.markCompleted()
                    trace.releaseSuspend.signal()
                    guard trace.recordWait(trace.producerDone.wait(timeout: .now() + .seconds(30))) else {
                        return
                    }
                    // Subsequent buffer/consume calls after completion must remain no-ops.
                    bp.didBuffer(chunk)
                    bp.didConsume(chunk)
                }
            }

            try await group.waitForAll()
        }

        let result = trace.snapshot()
        #expect(result.allWaitsSucceeded)
        #expect(!result.sawOverlap)
        #expect(result.events == [.suspendStart, .suspendEnd])
    }

    #if !canImport(FoundationNetworking)
        @Test("Backpressure.cancel() does not deadlock with URLProtocol stopLoading() reentrancy", .timeLimit(.minutes(2)))
        func testBackpressureCancelDoesNotDeadlockOnReentrancy() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let backpressureBox = Locked<ResponseBody.Backpressure?>(nil)
            let started = Flag()
            let stopEntered = Flag()
            let (url, key) = CancelProbeURLProtocol.url(
                .init(
                    completeImmediately: false,
                    onStart: { Task { await started.set() } },
                    onStop: {
                        if let bp = backpressureBox.withLock({ $0 }) {
                            bp.markCompleted()
                            bp.cancel()
                        }
                        Task { await stopEntered.set() }
                    }
                ))
            defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

            let task = session.dataTask(with: URLRequest(url: url))
            let backpressure = ResponseBody.Backpressure(task: task)
            backpressureBox.withLock { $0 = backpressure }
            task.resume()
            #expect(await eventually { await started.isSet })

            // Drive backpressure above highWaterMark then cancel while stopLoading re-enters.
            backpressure.didBuffer(ResponseBody.Backpressure.highWaterMark)
            let cancelOutcome = await outcome(within: .seconds(30)) {
                backpressure.cancel()
            }
            #expect(!cancelOutcome.didTimeOut)
            #expect(cancelOutcome.error == nil)
            #expect(await eventually { await stopEntered.isSet })
        }

        @Test("Concurrent Backpressure didBuffer/didConsume never strands URLSessionDataTask suspended", .timeLimit(.minutes(2)))
        func testBackpressureConcurrentSuspendResumeNeverStrands() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let (url, key) = CancelProbeURLProtocol.url(.init(completeImmediately: false))
            defer { CancelProbeURLProtocol.removeProbe(forKey: key) }
            let task = session.dataTask(with: URLRequest(url: url))
            let backpressure = ResponseBody.Backpressure(task: task)
            task.resume()
            defer { backpressure.cancel() }

            let chunk = ResponseBody.Backpressure.highWaterMark
            for _ in 0..<200 {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { backpressure.didBuffer(chunk) }
                    group.addTask { backpressure.didConsume(chunk) }
                }
            }
            // Drain any remaining buffered bytes; task must end up running, never stuck suspended.
            backpressure.didConsume(chunk * 4)
            #expect(task.state != .suspended)
        }
    #endif

    @Test("ResponseBody.Owner suppresses task.cancel() after natural completion and cancels at most once", .timeLimit(.minutes(2)))
    func testOwnerSuppressesCancelAfterCompletion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.protocolClasses = [CancelProbeURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // 1. After markCompleted(), Owner.cancel() and Owner.deinit must not invoke task.cancel().
        let completedStarted = Flag()
        let completedStops = Locked(0)
        let (completedURL, completedKey) = CancelProbeURLProtocol.url(
            .init(
                completeImmediately: false,
                onStart: { Task { await completedStarted.set() } },
                onStop: { completedStops.withLock { $0 += 1 } }
            ))
        defer { CancelProbeURLProtocol.removeProbe(forKey: completedKey) }
        let completedTask = session.dataTask(with: URLRequest(url: completedURL))
        defer { completedTask.cancel() }
        completedTask.resume()
        #expect(await eventually { await completedStarted.isSet })

        do {
            let completion = ResponseBody.Completion()
            completion.markCompleted()
            let owner = ResponseBody.Owner(
                task: completedTask, backpressure: nil, completion: completion)
            owner.cancel()
            _ = owner
        }
        #expect(completedTask.state == .running)
        #expect(completedStops.withLock { $0 } == 0)
        completedTask.cancel()

        // 2. Verify exact single-claim semantics directly on ResponseBody.Completion.
        let completion = ResponseBody.Completion()
        #expect(completion.claim() == true)
        #expect(completion.claim() == false)

        let alreadyDone = ResponseBody.Completion()
        alreadyDone.markCompleted()
        #expect(alreadyDone.claim() == false)

        // 3. Verify Owner cancels an active in-flight task exactly once across explicit cancel + deinit.
        let started = Flag()
        let cancelCount = Locked(0)
        let cancelFlag = Flag()
        let (cancelURL, cancelKey) = CancelProbeURLProtocol.url(
            .init(
                completeImmediately: false,
                onStart: { Task { await started.set() } },
                onStop: {
                    cancelCount.withLock { $0 += 1 }
                    Task { await cancelFlag.set() }
                }
            ))
        defer { CancelProbeURLProtocol.removeProbe(forKey: cancelKey) }
        do {
            let task = session.dataTask(with: URLRequest(url: cancelURL))
            task.resume()
            #expect(await eventually { await started.isSet })
            let owner = ResponseBody.Owner(
                task: task, backpressure: nil, completion: ResponseBody.Completion())
            owner.cancel()
            owner.cancel()
        }
        #expect(await eventually { await cancelFlag.isSet })
        #expect(cancelCount.withLock { $0 } == 1)
    }

    #if canImport(FoundationNetworking)
        @Test("StreamingSessionDelegate completedEarly stays empty after natural completion and Owner deinit", .timeLimit(.minutes(2)))
        func testStreamingSessionDelegateCompletedEarlyStaysEmptyAfterCompletion() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            let streaming = StreamingSession(configuration: config)
            defer { streaming.invalidate(along: session) }

            for _ in 0..<2 {
                let (url, key) = CancelProbeURLProtocol.url(.init(completeImmediately: true))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let collected: Data
                do {
                    let (body, _) = try await session.responseBody(
                        for: URLRequest(url: url), streaming: streaming)
                    collected = try await body.collect()
                    body.cancel()
                }
                #expect(collected == Data("ok".utf8))
            }
            #expect(streaming.delegate.completedEarlyCount == 0)
        }

        @Test("StreamingSessionDelegate ignores late or duplicate didCompleteWithError without leaking completedEarly", .timeLimit(.minutes(2)))
        func testStreamingSessionDelegateIgnoresDuplicateCompletionWithoutLeak() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let delegate = StreamingSessionDelegate()
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            // 1. A late/untracked didCompleteWithError for a task not awaiting registration
            //    must be ignored rather than written into completedEarly.
            let untrackedTask = session.dataTask(with: URLRequest(url: URL(string: "http://localhost/untracked")!))
            delegate.urlSession(session, task: untrackedTask, didCompleteWithError: URLError(.cancelled))
            #expect(delegate.completedEarlyCount == 0)

            // 2. After a task starts and completes normally (removing its pending entry),
            //    a duplicate didCompleteWithError (simulating a raced task.cancel()) must not
            //    populate completedEarly.
            let (url, key) = CancelProbeURLProtocol.url(.init(completeImmediately: true))
            defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

            let (bodyStream, bodyContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let completion = ResponseBody.Completion()
            let task = session.dataTask(with: URLRequest(url: url))
            _ = try await delegate.start(task, body: bodyContinuation, completion: completion)
            var collected = Data()
            for try await chunk in bodyStream {
                collected.append(chunk)
            }
            #expect(collected == Data("ok".utf8))
            #expect(delegate.completedEarlyCount == 0)

            delegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
            #expect(delegate.completedEarlyCount == 0)

            // 3. A pre-cancelled start() short-circuits before resuming the task,
            //    finishes the body stream with CancellationError, claims completion,
            //    still invokes `resumed`, and leaves completedEarly empty after draining.
            let cancelQueue = OperationQueue()
            cancelQueue.maxConcurrentOperationCount = 1
            cancelQueue.isSuspended = true
            let cancelDelegate = StreamingSessionDelegate()
            let cancelSession = URLSession(
                configuration: config, delegate: cancelDelegate, delegateQueue: cancelQueue)
            defer {
                cancelQueue.isSuspended = false
                cancelSession.invalidateAndCancel()
            }

            let startCount = Mutex(0)
            let resumedCount = Mutex(0)
            let (holdURL, holdKey) = CancelProbeURLProtocol.url(
                .init(
                    completeImmediately: false,
                    onStart: { startCount.withLock { $0 += 1 } }
                ))
            defer { CancelProbeURLProtocol.removeProbe(forKey: holdKey) }
            let (cancelBodyStream, cancelBodyContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
            let cancelCompletion = ResponseBody.Completion()
            let cancelledTask = cancelSession.dataTask(with: URLRequest(url: holdURL))
            let cancelledStart = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await cancelDelegate.start(
                    cancelledTask, body: cancelBodyContinuation, completion: cancelCompletion,
                    resumed: { resumedCount.withLock { $0 += 1 } })
            }
            let cancelledResult = await outcome(within: .seconds(30)) { try await cancelledStart.value }
            #expect(!cancelledResult.didTimeOut)
            #expect(cancelledResult.error is CancellationError)
            #expect(resumedCount.withLock { $0 } == 1)
            #expect(startCount.withLock { $0 } == 0)
            #expect(cancelCompletion.claim() == false)
            await #expect(throws: CancellationError.self) {
                for try await _ in cancelBodyStream {}
            }
            cancelQueue.isSuspended = false
            await withCheckedContinuation { continuation in
                cancelQueue.addOperation { continuation.resume() }
            }
            #expect(cancelDelegate.completedEarlyCount == 0)
        }

        @Test("StreamingSessionDelegate handles completedEarly during awaitingRegistration for error and nil", .timeLimit(.minutes(2)))
        func testStreamingSessionDelegateCompletedEarlyPath() async {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let delegate = StreamingSessionDelegate()
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let cases: [(injected: Swift.Error?, expectedCode: URLError.Code)] = [
                (URLError(.timedOut), .timedOut),
                (nil, .badServerResponse),
            ]
            for (injected, expectedCode) in cases {
                let startCount = Mutex(0)
                let resumedCount = Mutex(0)
                let (url, key) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: false,
                        onStart: { startCount.withLock { $0 += 1 } }
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let (bodyStream, bodyContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
                let completion = ResponseBody.Completion()
                let task = session.dataTask(with: URLRequest(url: url))

                let startError = await #expect(throws: URLError.self) {
                    _ = try await delegate.start(
                        task,
                        body: bodyContinuation,
                        completion: completion,
                        beforeRegistration: {
                            delegate.urlSession(session, task: task, didCompleteWithError: injected)
                        },
                        resumed: { resumedCount.withLock { $0 += 1 } }
                    )
                }
                #expect(startError?.code == expectedCode)
                let bodyError = await #expect(throws: URLError.self) {
                    for try await _ in bodyStream {}
                }
                #expect(bodyError?.code == expectedCode)
                #expect(resumedCount.withLock { $0 } == 1)
                #expect(startCount.withLock { $0 } == 0)
                #expect(completion.claim() == false)
                #expect(delegate.completedEarlyCount == 0)
            }
        }

        @Test("StreamingSessionDelegate caps buffered bytes and cancels task when maximumBytes is reached", .timeLimit(.minutes(2)))
        func testStreamingSessionDelegateBoundedStreamingCapsAndCancels() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            let streaming = StreamingSession(configuration: config)
            defer { streaming.invalidate(along: session) }

            // 1. Over cap on an open stream with a post-truncation chunk: cancels on the
            //    delegate queue before the consumer reads `body`, ignores extra chunks
            //    after truncation, and delivers exactly `maximumBytes` cleanly.
            do {
                let stopCount = Mutex(0)
                let (url, key) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: false,
                        chunks: [Data("0123456789".utf8), Data("abcdefghij".utf8), Data("KLMNOPQRST".utf8)],
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let (body, _) = try await session.responseBody(
                    for: URLRequest(url: url), streaming: streaming, maximumBytes: 15)
                defer { body.cancel() }

                #expect(await eventually { stopCount.withLock { $0 } == 1 })
                let collected = try await body.collect()
                #expect(collected == Data("0123456789abcde".utf8))
                #expect(stopCount.withLock { $0 } == 1)
            }

            // 2. Exact-cap boundary (`data.count == remaining`) on an open stream:
            //    truncates and cancels immediately once `maximumBytes` bytes arrive.
            do {
                let stopCount = Mutex(0)
                let (url, key) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: false,
                        chunks: [Data("0123456789".utf8), Data("abcde".utf8)],
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let (body, _) = try await session.responseBody(
                    for: URLRequest(url: url), streaming: streaming, maximumBytes: 15)
                defer { body.cancel() }

                #expect(await eventually { stopCount.withLock { $0 } == 1 })
                let collected = try await body.collect()
                #expect(collected == Data("0123456789abcde".utf8))
                #expect(stopCount.withLock { $0 } == 1)
            }

            // 3. maximumBytes == 0 (headers-only): ignores empty chunks and cancels
            //    immediately on the first non-empty chunk while buffering zero bytes.
            do {
                let (emptyURL, emptyKey) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: false,
                        chunks: [Data()],
                        failAtEnd: true
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: emptyKey) }

                let (emptyBody, _) = try await session.responseBody(
                    for: URLRequest(url: emptyURL), streaming: streaming, maximumBytes: 0)
                defer { emptyBody.cancel() }
                let emptyError = await #expect(throws: URLError.self) {
                    _ = try await emptyBody.collect()
                }
                #expect(emptyError?.code == .networkConnectionLost)

                let stopCount = Mutex(0)
                let (url, key) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: false,
                        chunks: [Data(), Data("unexpected-body".utf8)],
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let (body, _) = try await session.responseBody(
                    for: URLRequest(url: url), streaming: streaming, maximumBytes: 0)
                defer { body.cancel() }

                #expect(await eventually { stopCount.withLock { $0 } == 1 })
                let collected = try await body.collect()
                #expect(collected.isEmpty)
            }

            // 4. Under cap: completes naturally with all bytes intact.
            do {
                let (url, key) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: true,
                        chunks: [Data("01234".utf8), Data("56789".utf8)]
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let (body, _) = try await session.responseBody(
                    for: URLRequest(url: url), streaming: streaming, maximumBytes: 15)
                defer { body.cancel() }

                let collected = try await body.collect()
                #expect(collected == Data("0123456789".utf8))
            }

            // 5. Error below cap is preserved with its original code and not masked as truncation.
            do {
                let (url, key) = CancelProbeURLProtocol.url(
                    .init(
                        completeImmediately: false,
                        chunks: [Data("0123456789".utf8)],
                        failAtEnd: true
                    ))
                defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

                let (body, _) = try await session.responseBody(
                    for: URLRequest(url: url), streaming: streaming, maximumBytes: 15)
                defer { body.cancel() }

                let error = await #expect(throws: URLError.self) {
                    _ = try await body.collect()
                }
                #expect(error?.code == .networkConnectionLost)
            }

            #expect(streaming.delegate.completedEarlyCount == 0)
        }

        @Test("withStreamedResponse forwards maximumBytes to Linux StreamingSessionDelegate", .timeLimit(.minutes(2)))
        func testWithStreamedResponseForwardsMaximumBytesOnLinux() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.protocolClasses = [CancelProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let stopCount = Mutex(0)
            let (url, key) = CancelProbeURLProtocol.url(
                .init(
                    completeImmediately: false,
                    chunks: [Data("0123456789".utf8), Data("abcdefghij".utf8)],
                    onStop: { stopCount.withLock { $0 += 1 } }
                ))
            defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

            let redirects = OAuthRedirectGuard(
                policy: .validated, validator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true))
            let collected = try await session.withStreamedResponse(
                for: URLRequest(url: url), redirects: redirects, maximumBytes: 12
            ) { body, _ in
                // Must cancel on the delegate queue before the handler reads `body`.
                #expect(await eventually { stopCount.withLock { $0 } == 1 })
                return try await body.collect()
            }
            #expect(collected == Data("0123456789ab".utf8))
            #expect(stopCount.withLock { $0 } == 1)
        }
    #endif

    @Test("streamByteCap adds sentinel byte without overflowing Int.max, and oauthData accepts maximumResponseBytes: .max", .timeLimit(.minutes(2)))
    func testStreamByteCapAndOAuthDataMaxLimit() async throws {
        #expect(ResponseBody.streamByteCap(forLimit: -5) == 1)
        #expect(ResponseBody.streamByteCap(forLimit: 0) == 1)
        #expect(ResponseBody.streamByteCap(forLimit: 10) == 11)
        #expect(ResponseBody.streamByteCap(forLimit: .max) == nil)

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.protocolClasses = [CancelProbeURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (url, key) = CancelProbeURLProtocol.url(
            .init(
                completeImmediately: true,
                chunks: [Data("hello-max".utf8)]
            ))
        defer { CancelProbeURLProtocol.removeProbe(forKey: key) }

        let (data, response) = try await session.oauthData(
            for: URLRequest(url: url),
            redirects: .validated,
            validator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true),
            maximumResponseBytes: .max
        )
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == Data("hello-max".utf8))
    }

    @Test("responseBody onResumed fires before headers, once across redirects, and on invalidated session", .timeLimit(.minutes(2)))
    func testResponseBodyOnResumedContract() async throws {
        final class AtomicCount: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        // Case 1: onResumed fires synchronously on task resumption before response headers arrive.
        do {
            let key = UUID().uuidString
            let headersGate = AuthorizerGate()
            let resumedCount = AtomicCount()
            let headersSent = Mutex(false)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await headersGate.wait()
                headersSent.withLock { $0 = true }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/plain"])!
                return (response, Data("ok".utf8))
            }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [IsolatedMockURLProtocol.self]
            config.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let session = URLSession(configuration: config)
            let streaming = StreamingSession(configuration: config)
            defer { streaming.invalidate(along: session) }

            let fetchTask = Task {
                let (body, response) = try await session.responseBody(
                    for: URLRequest(url: URL(string: "http://127.0.0.1:9/mcp")!),
                    streaming: streaming,
                    onResumed: { resumedCount.increment() }
                )
                let data = try await body.collect()
                return ((response as? HTTPURLResponse)?.statusCode, data)
            }
            defer {
                fetchTask.cancel()
                Task { await headersGate.open() }
            }

            #expect(await eventually { resumedCount.value == 1 })
            #expect(!headersSent.withLock { $0 })

            await headersGate.open()
            let (status, data) = try await fetchTask.value
            #expect(status == 200)
            #expect(data == Data("ok".utf8))
            #expect(resumedCount.value == 1)
        }

        // Case 2: Following a 302 redirect invokes onResumed exactly once for the initial request.
        do {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let resumedCount = AtomicCount()
            let seenPaths = Mutex<[String]>([])
            let finalURL = "\(server.baseURL)/final"

            server.respond = { request in
                seenPaths.withLock { $0.append(request.path) }
                if request.path == "/start" {
                    return (302, ["Location": finalURL], Data())
                }
                return (200, ["Content-Type": "text/plain"], Data("redirected".utf8))
            }

            let config = URLSessionConfiguration.ephemeral
            let session = URLSession(configuration: config)
            let redirects = OAuthRedirectGuard(
                policy: .validated, validator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true))
            let streaming = StreamingSession(configuration: config, redirects: redirects)
            defer { streaming.invalidate(along: session) }

            let (body, response) = try await session.responseBody(
                for: URLRequest(url: try #require(URL(string: "\(server.baseURL)/start"))),
                streaming: streaming,
                onResumed: { resumedCount.increment() }
            )
            let data = try await body.collect()
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(data == Data("redirected".utf8))
            #expect(seenPaths.withLock { $0 } == ["/start", "/final"])
            #expect(resumedCount.value == 1)
        }

        // Case 3: An already-invalidated StreamingSession still invokes onResumed before throwing connectionClosed.
        do {
            let config = URLSessionConfiguration.ephemeral
            let session = URLSession(configuration: config)
            let streaming = StreamingSession(configuration: config)
            streaming.invalidate(along: session)

            let resumedCount = Mutex(0)
            await #expect(throws: MCPError.connectionClosed) {
                _ = try await session.responseBody(
                    for: URLRequest(url: URL(string: "http://127.0.0.1:9/mcp")!),
                    streaming: streaming,
                    onResumed: { resumedCount.withLock { $0 += 1 } }
                )
            }
            #expect(resumedCount.withLock { $0 } == 1)
        }
    }
}
