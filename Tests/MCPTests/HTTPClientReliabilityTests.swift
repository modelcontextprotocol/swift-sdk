@preconcurrency import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Retry bounds, reconnection backoff, cancellation of in-flight POSTs, and
// authorization challenges on GET streams.

@Suite("HTTP client retry bounds")
struct HTTPClientRetryBoundsTests {
    @Test("A server's retry value is clamped")
    func clampsRetry() {
        #expect(HTTPClientTransport.clampedRetryInterval(1) == 10)
        #expect(HTTPClientTransport.clampedRetryInterval(3000) == 3000)
        #expect(HTTPClientTransport.clampedRetryInterval(Int.max) == 60_000)
    }

    @Test("Reconnection waits double after each failure past the first, up to a cap")
    func backsOff() {
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 3000, consecutiveFailures: 0) == 3000)
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 3000, consecutiveFailures: 1) == 3000)
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 3000, consecutiveFailures: 2) == 6000)
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 10, consecutiveFailures: 4) == 80)
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 3000, consecutiveFailures: 10) == 60_000)
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 60_000, consecutiveFailures: 1000) == 60_000)
    }

    @Test("Reconnection waits saturate at the cap instead of overflowing Int")
    func backoffSaturates() throws {
        // 60 s doubled 16 times is past Int32.max, the Int of arm64_32; an
        // interval near Int.max overflows a 64-bit Int the same way.
        #expect(HTTPClientTransport.reconnectDelay(retryInterval: 60_000, consecutiveFailures: 17) == 60_000)
        for interval in [Int.max / 2, Int.max] {
            for failures in [2, 17, 64, Int.max] {
                #expect(
                    HTTPClientTransport.reconnectDelay(retryInterval: interval, consecutiveFailures: failures)
                        == 60_000)
            }
        }

        // A retry: field at or past Int's range, as the transport reads it.
        for field in ["9223372036854775807", "99999999999999999999999"] {
            var parser = ServerSentEventParser()
            var event: ServerSentEvent?
            for byte in "retry: \(field)\n\n".utf8 { event = try parser.consume(byte) ?? event }
            let retry = HTTPClientTransport.clampedRetryInterval(try #require(event?.retry))
            #expect(retry == 60_000)
            for failures in 0...64 {
                #expect(HTTPClientTransport.reconnectDelay(retryInterval: retry, consecutiveFailures: failures) == 60_000)
            }
        }
    }

    @Test("Jittered reconnection waits honor retry: on the first reconnect and use equal jitter after")
    func jitteredBackoff() {
        // First reconnect honors the server's retry: interval regardless of randomUnit.
        for failures in [0, 1] {
            for unit in [0.0, 0.5, 1.0] {
                #expect(
                    HTTPClientTransport.jitteredReconnectDelay(
                        retryInterval: 3000, consecutiveFailures: failures, randomUnit: { unit }) == 3000)
            }
        }
        // Subsequent failures apply equal jitter in [0.5 * base, base].
        #expect(
            HTTPClientTransport.jitteredReconnectDelay(
                retryInterval: 3000, consecutiveFailures: 2, randomUnit: { 0.0 }) == 3000)
        #expect(
            HTTPClientTransport.jitteredReconnectDelay(
                retryInterval: 3000, consecutiveFailures: 2, randomUnit: { 0.5 }) == 4500)
        #expect(
            HTTPClientTransport.jitteredReconnectDelay(
                retryInterval: 3000, consecutiveFailures: 2, randomUnit: { 1.0 }) == 6000)
        // Out-of-range randomUnit is clamped to 0...1 and never exceeds maxReconnectDelay.
        #expect(
            HTTPClientTransport.jitteredReconnectDelay(
                retryInterval: 3000, consecutiveFailures: 10, randomUnit: { -1.0 }) == 30_000)
        #expect(
            HTTPClientTransport.jitteredReconnectDelay(
                retryInterval: 3000, consecutiveFailures: 10, randomUnit: { 2.0 }) == 60_000)
        #expect(
            HTTPClientTransport.jitteredReconnectDelay(
                retryInterval: 3000, consecutiveFailures: 2, randomUnit: { .nan }) == 6000)
    }

    @Test("The requestId of notifications/cancelled is read as a typed routing key")
    func cancelledRequestID() {
        func id(_ json: String) -> ID? { JSONRPCMessageKind.cancelledRequestID(in: Data(json.utf8)) }
        #expect(id(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r1"}}"#) == .string("r1"))
        #expect(id(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#) == .number(7))
        #expect(id(#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"requestId":"r1"}}"#) == nil)
        #expect(id(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{}}"#) == nil)
    }

    @Test("An answer with a method beside its result names the request it answers, as Client reads it")
    func answeredRequestIDWithMethod() {
        func id(_ json: String) -> ID? { HTTPClientTransport.answeredRequestID(in: Data(json.utf8)) }
        #expect(id(#"{"jsonrpc":"2.0","id":"r1","method":"tools/list","result":{}}"#) == .string("r1"))
        #expect(id(#"{"jsonrpc":"2.0","id":7,"method":"m","error":{"code":-32603,"message":"x"}}"#) == .number(7))
        // It does not read as a response.
        #expect(id(#"{"jsonrpc":"2.0","id":"r1","method":"m","error":5}"#) == nil)
    }
}

/// Collects log messages and metadata at `minimumLevel` (default: warning) and above.
final class CapturingLogHandler: LogHandler, @unchecked Sendable {
    struct Entry: Sendable {
        let message: String
        let metadata: Logger.Metadata
    }

    private let lock = NSLock()
    private var captured: [Entry] = []
    private let minimumLevel: Logger.Level
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    init(minimumLevel: Logger.Level = .warning) {
        self.minimumLevel = minimumLevel
    }

    var entries: [Entry] { lock.withLock { captured } }
    var messages: [String] { lock.withLock { captured.map(\.message) } }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        guard level >= minimumLevel else { return }
        lock.withLock {
            let merged = self.metadata.merging(metadata ?? [:]) { _, new in new }
            captured.append(Entry(message: message.description, metadata: merged))
        }
    }
}

@Suite("HTTP status error descriptions")
struct HTTPStatusErrorDescriptionTests {
    @Test("A logged status error names the response headers without their values")
    func debugDescriptionOmitsHeaderValues() {
        let status = HTTPStatusError(
            statusCode: 401,
            headers: ["Set-Cookie": "session=secret-cookie", "WWW-Authenticate": #"Bearer realm="secret-realm""#])
        let error = MCPError.transportError(status)
        for text in [String(reflecting: error), "\(error)", String(reflecting: status), "\(status)"] {
            #expect(!text.contains("secret"), "\(text)")
            #expect(text.contains("Set-Cookie"))
        }
        #expect(
            String(reflecting: status)
                == #"HTTPStatusError(statusCode: 401, isSessionExpired: false, headers: ["Set-Cookie", "WWW-Authenticate"])"#)
        #expect(status.value(forHeader: "set-cookie") == "session=secret-cookie")
    }
}

@Suite("HTTP client connection limit warning")
struct HTTPClientConnectionLimitTests {
    @Test("A configuration at the platform's default connection limit is reported")
    func warnsAtPlatformDefault() {
        let handler = CapturingLogHandler()
        let logger = Logger(label: "test", factory: { _ in handler })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 6
        _ = HTTPClientTransport(
            endpoint: URL(string: "http://127.0.0.1:9/mcp")!, configuration: configuration, logger: logger)
        #expect(handler.messages.contains { $0.contains("connections per host") })
    }

    @Test("The default configuration is not reported")
    func silentByDefault() {
        let handler = CapturingLogHandler()
        let logger = Logger(label: "test", factory: { _ in handler })
        _ = HTTPClientTransport(endpoint: URL(string: "http://127.0.0.1:9/mcp")!, logger: logger)
        #expect(handler.messages.isEmpty)
    }
}

#if swift(>=6.1)

    private actor RecordedRequests {
        private(set) var all: [URLRequest] = []
        private var waiters: [(method: String, count: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func append(_ request: URLRequest) {
            all.append(request)
            let ready = waiters.filter { count(of: $0.method) >= $0.count }
            waiters.removeAll { count(of: $0.method) >= $0.count }
            for waiter in ready { waiter.continuation.resume() }
        }

        var gets: [URLRequest] { all.filter { $0.httpMethod == "GET" } }

        /// Returns once the mock has received `count` requests with `method`.
        func waitFor(_ count: Int, _ method: String) async {
            guard self.count(of: method) < count else { return }
            await withCheckedContinuation { waiters.append((method, count, $0)) }
        }

        /// Whether a GET arrives within `limit`.
        func receivesGET(within limit: Duration) async -> Bool {
            await eventually(within: limit) { await !self.gets.isEmpty }
        }

        private func count(of method: String) -> Int {
            all.filter { $0.httpMethod == method }.count
        }
    }

    /// An authorizer whose token changes after each challenge it handles.
    private final class ChallengeCountingAuthorizer: HTTPClientAuthorizer, Sendable {
        private struct State {
            var token = "old"
            var challenges: [Int] = []
            var sent: [String?] = []
        }
        private let state = Mutex(State())

        var maximumAuthorizationAttempts: Int { 3 }
        var handledChallenges: [Int] { state.withLock { $0.challenges } }
        /// The `Authorization` value of each challenged request.
        var sentAuthorizations: [String?] { state.withLock { $0.sent } }

        func prepare(for endpoint: URL, session: URLSession) async throws {}

        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            state.withLock { ["Authorization": "Bearer \($0.token)"] }
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            state.withLock { state in
                state.sent.append(challenge.sentAuthorization)
                state.challenges.append(challenge.statusCode)
                state.token = "new"
            }
            return .retry
        }
    }

    /// An authorizer that throws `CancellationError` at one stage, as one
    /// whose authorization flow the user cancelled does.
    private final class CancellingAuthorizer: HTTPClientAuthorizer, Sendable {
        enum Stage: Sendable { case prepare, headers, challenge }

        let stage: Stage
        init(_ stage: Stage) { self.stage = stage }

        var maximumAuthorizationAttempts: Int { 3 }

        func prepare(for endpoint: URL, session: URLSession) async throws {
            if stage == .prepare { throw CancellationError() }
        }

        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            if stage == .headers { throw CancellationError() }
            return ["Authorization": "Bearer t"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            if stage == .challenge { throw CancellationError() }
            return .unhandled
        }
    }

    /// Fails the test when `operation` takes longer than `limit`.
    private func finishes<T: Sendable>(
        within limit: Duration, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Yields each message logged at debug level and above to `sink`.
    struct StreamingLogHandler: LogHandler {
        let sink: AsyncStream<String>.Continuation
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .debug

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(
            level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
            source: String, file: String, function: String, line: UInt
        ) {
            sink.yield(message.description)
        }
    }

    /// Returns once a POST stream ended without its response. The transport
    /// logs this just before it waits to resume the stream, without
    /// suspending in between, so a call to the transport runs during the wait.
    private func waitForStreamEnd(_ messages: AsyncStream<String>) async {
        for await message in messages where message.contains("SSE event stream completed") { return }
    }

    @Suite("HTTP client reliability", .serialized)
    struct HTTPClientReliabilityTests {
        let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
        let request = Data(#"{"jsonrpc":"2.0","id":"r1","method":"tools/call","params":{"name":"slow"}}"#.utf8)
        let response = #"{"jsonrpc":"2.0","id":"r1","result":{"content":[]}}"#

        func sse(_ body: String, status: Int = 200, headers: [String: String] = [:]) -> (HTTPURLResponse, Data) {
            var fields = ["Content-Type": "text/event-stream", "Mcp-Session-Id": "s1"]
            fields.merge(headers) { _, new in new }
            return (
                HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!,
                Data(body.utf8)
            )
        }

        func makeTransport(
            opensStandaloneStream: Bool = false, sessionIDWaitTimeout: Duration = .milliseconds(50),
            authorizer: (any HTTPClientAuthorizer)? = nil, logger: Logger? = nil
        ) -> (HTTPClientTransport, String) {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: opensStandaloneStream,
                sessionIDWaitTimeout: sessionIDWaitTimeout, protocolVersion: Version.latestHandshake, authorizer: authorizer, logger: logger)
            return (transport, key)
        }

        /// A transport whose log messages arrive on the returned stream.
        func makeLoggingTransport() -> (HTTPClientTransport, String, AsyncStream<String>) {
            let (messages, sink) = AsyncStream<String>.makeStream()
            let logger = Logger(label: "mcp.test.reliability") { _ in StreamingLogHandler(sink: sink) }
            let (transport, key) = makeTransport(logger: logger)
            return (transport, key, messages)
        }

        func firstMessage(_ transport: HTTPClientTransport) async throws -> String? {
            for try await data in await transport.receive() {
                return String(decoding: data, as: UTF8.self)
            }
            return nil
        }

        @Test("Disconnect ends a response stream waiting a server-chosen delay to resume", .timeLimit(.minutes(2)))
        func disconnectEndsResumptionWait() async throws {
            let (transport, key, logs) = makeLoggingTransport()
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return sse("id: e1\nretry: 9223372036854775807\ndata: \n\n")
            }
            try await transport.connect()
            let send = Task { [request] in try? await transport.send(request) }
            await waitForStreamEnd(logs)
            await transport.disconnect()
            let ended = try await finishes(within: .seconds(5)) { await send.value; return true }
            #expect(ended == true)
            #expect(await requests.gets.isEmpty)
        }

        @Test("notifications/cancelled stops reading and resuming the cancelled request's stream", .timeLimit(.minutes(2)))
        func cancelledNotificationStopsPost() async throws {
            let (transport, key, logs) = makeLoggingTransport()
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if let body = request.httpBodyStreamData(), String(decoding: body, as: UTF8.self).contains("cancelled") {
                    return (
                        HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                        Data()
                    )
                }
                return sse("id: e1\nretry: 30000\ndata: \n\n")
            }
            try await transport.connect()
            let send = Task { [request] in try await transport.send(request) }
            await waitForStreamEnd(logs)
            let cancel = Data(
                #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r1"}}"#.utf8)
            try await transport.send(cancel)
            let outcome = try await finishes(within: .seconds(5)) { () -> String in
                do {
                    try await send.value
                    return "returned"
                } catch is CancellationError {
                    return "cancelled"
                } catch {
                    return "\(error)"
                }
            }
            #expect(outcome == "cancelled")
            #expect(await requests.gets.isEmpty)
            await transport.disconnect()
        }

        @Test("A second send with the same request ID cancels the first and remains cancellable", .timeLimit(.minutes(2)))
        func duplicateRequestIDCancelsFirstAndKeepsSecondTracked() async throws {
            let (transport, key, logs) = makeLoggingTransport()
            let postCount = Mutex(0)
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                guard request.httpMethod == "POST" else {
                    return sse("", status: 405)
                }
                let n = postCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                return sse("id: e\(n)\nretry: 60000\ndata: \n\n")
            }
            try await transport.connect()
            let first = Task { [request] in try await transport.send(request) }
            await waitForStreamEnd(logs)

            // Sending the same request ID again cancels the first POST instead of orphaning it.
            let second = Task { [request] in try await transport.send(request) }
            let firstOutcome = try await finishes(within: .seconds(30)) { () -> String in
                do {
                    try await first.value
                    return "returned"
                } catch is CancellationError {
                    return "cancelled"
                } catch {
                    return "\(error)"
                }
            }
            #expect(firstOutcome == "cancelled")

            // Wait until the second POST also enters resumption wait, then cancel it by ID:
            // the first send's cleanup must not have cleared the second's tracking entry.
            await waitForStreamEnd(logs)
            await transport.cancelRequest(.string("r1"))
            let secondOutcome = try await finishes(within: .seconds(30)) { () -> String in
                do {
                    try await second.value
                    return "returned"
                } catch is CancellationError {
                    return "cancelled"
                } catch {
                    return "\(error)"
                }
            }
            #expect(secondOutcome == "cancelled")
            await transport.disconnect()
        }

        @Test(
            "A superseded POST's authorization releases its waiters and leaves the replacement's record intact",
            .timeLimit(.minutes(2)))
        func duplicateRequestIDSupersedesAuthorization() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
            let modifierCalls = Mutex(0)
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                sessionIDWaitTimeout: .milliseconds(50),
                requestModifier: { _ in
                    let call = modifierCalls.withLock { calls -> Int in
                        calls += 1
                        return calls
                    }
                    // The first send's authorization stays in progress until it is cancelled.
                    if call == 1 { try await Task.sleep(for: .seconds(600)) }
                })
            let response = response
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                sse("data: \(response)\n\n")
            }
            try await transport.connect()

            let first = Task { [request] () -> String in
                do {
                    try await transport.send(request)
                    return "returned"
                } catch {
                    return "threw"
                }
            }
            #expect(await eventually { modifierCalls.withLock { $0 } >= 1 })
            let waiter = Task { await transport.authorizationEnd(of: .string("r1")) }
            #expect(await eventually { await transport.authorizationWaiterCount == 1 })

            // The second send supersedes the first while its authorization is in progress.
            try await transport.send(request)

            let firstOutcome = try await finishes(within: .seconds(30)) { await first.value }
            #expect(firstOutcome == "threw")
            // The waiter is released when the first authorization is superseded. It may see no
            // record yet if it resumes before the replacement has recorded its own end.
            let released = try await finishes(within: .seconds(30)) { _ = await waiter.value; return true }
            #expect(released == true, "a waiter on the superseded authorization was not released")
            #expect(await transport.authorizationEnd(of: .string("r1")) != nil)
            #expect(modifierCalls.withLock { $0 } == 2)
            await transport.disconnect()
        }

        @Test(
            "Cancelled POST does not run subsequent authorization closures or yield stale JSON",
            .timeLimit(.minutes(2)))
        func cancelledPostSkipsAuthorizationAndStaleJSON() async throws {
            final class GateAuthorizer: HTTPClientAuthorizer, Sendable {
                var maximumAuthorizationAttempts: Int { 3 }
                let prepareEntered = Mutex(false)
                let headerCalls = Mutex(0)
                let gate: AsyncStream<Void>
                let release: AsyncStream<Void>.Continuation

                init() {
                    let (stream, continuation) = AsyncStream<Void>.makeStream()
                    self.gate = stream
                    self.release = continuation
                }

                func prepare(for endpoint: URL, session: URLSession) async throws {
                    let shouldWait = prepareEntered.withLock { entered -> Bool in
                        if entered { return false }
                        entered = true
                        return true
                    }
                    if shouldWait {
                        // Return normally after cancellation so post() reaches the next step
                        // while Task.isCancelled is true.
                        for await _ in gate { break }
                    }
                }

                func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
                    headerCalls.withLock { $0 += 1 }
                    return ["Authorization": "Bearer tok"]
                }

                func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
                    -> HTTPChallengeResult
                {
                    .unhandled
                }
            }

            // Part 1: cancelled POST must not run requestModifier or authorizationHeaders untracked.
            do {
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
                configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
                let authorizer = GateAuthorizer()
                let modifierCalls = Locked(0)
                let transport = HTTPClientTransport(
                    endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                    sessionIDWaitTimeout: .milliseconds(50),
                    authorizer: authorizer,
                    requestModifier: { _ in
                        modifierCalls.withLock { $0 += 1 }
                    })
                let response = response
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    sse("data: \(response)\n\n")
                }
                try await transport.connect()

                let first = Task { [request] () -> String in
                    do {
                        try await transport.send(request)
                        return "returned"
                    } catch is CancellationError {
                        return "cancelled"
                    } catch {
                        return "\(error)"
                    }
                }
                #expect(await eventually { authorizer.prepareEntered.withLock { $0 } })
                // Supersede the first POST while it is in prepare(); second completes normally.
                try await transport.send(request)
                // Now let the cancelled first POST return from prepare().
                authorizer.release.yield()
                authorizer.release.finish()

                let firstOutcome = try await finishes(within: .seconds(30)) { await first.value }
                #expect(firstOutcome == "cancelled")
                // Only the second (non-cancelled) POST should have invoked requestModifier and headers.
                #expect(modifierCalls.withLock { $0 } == 1)
                #expect(authorizer.headerCalls.withLock { $0 } == 1)
                await transport.disconnect()
            }

            // Part 2: cancelled POST must not mutate sessionID or yield a stale JSON response
            // even when cancellation lands after response headers arrive (in didReceiveResponse/processResponse).
            do {
                final class ResponseGateAuthorizer: HTTPClientAuthorizer, Sendable {
                    var maximumAuthorizationAttempts: Int { 3 }
                    let responseReceived = Locked(false)
                    let gate: AsyncStream<Void>
                    let release: AsyncStream<Void>.Continuation

                    init() {
                        let (stream, continuation) = AsyncStream<Void>.makeStream()
                        self.gate = stream
                        self.release = continuation
                    }

                    func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
                        ["Authorization": "Bearer tok"]
                    }

                    func didReceiveResponse(headers: [String: String], for url: URL) async {
                        let shouldWait = responseReceived.withLock { seen -> Bool in
                            if seen { return false }
                            seen = true
                            return true
                        }
                        if shouldWait {
                            for await _ in gate { break }
                        }
                    }

                    func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
                        -> HTTPChallengeResult
                    {
                        .unhandled
                    }
                }

                let authorizer = ResponseGateAuthorizer()
                let (transport, key) = makeTransport(authorizer: authorizer)
                let requestCount = Locked(0)
                let endpoint = self.endpoint
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    let call = requestCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if call == 1 {
                        let staleResponse = HTTPURLResponse(
                            url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                "Content-Type": "application/json",
                                "Mcp-Session-Id": "stale-session",
                            ])!
                        return (staleResponse, Data(#"{"jsonrpc":"2.0","id":"r1","result":{"from":"stale"}}"#.utf8))
                    }
                    let freshResponse = HTTPURLResponse(
                        url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "application/json",
                            "Mcp-Session-Id": "fresh-session",
                        ])!
                    return (freshResponse, Data(#"{"jsonrpc":"2.0","id":"r1","result":{"from":"fresh"}}"#.utf8))
                }
                try await transport.connect()

                let received = Locked<[String]>([])
                let receiver = Task {
                    for try await data in await transport.receive() {
                        received.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
                    }
                }

                let first = Task { [request] () -> String in
                    do {
                        try await transport.send(request)
                        return "returned"
                    } catch is CancellationError {
                        return "cancelled"
                    } catch {
                        return "\(error)"
                    }
                }
                // Wait until call 1 has already received its HTTP 200 JSON response and is paused
                // in noteResponse (just before processResponse).
                #expect(await eventually { authorizer.responseReceived.withLock { $0 } })
                // Supersede call 1 with call 2; call 2 delivers "fresh" and sets "fresh-session".
                try await transport.send(request)
                // Release call 1 into processResponse while its task is cancelled.
                authorizer.release.yield()
                authorizer.release.finish()

                let firstOutcome = try await finishes(within: .seconds(30)) { await first.value }
                #expect(firstOutcome == "cancelled")
                #expect(await eventually { received.withLock { !$0.isEmpty } })
                await transport.disconnect()
                _ = try? await receiver.value

                let messages = received.withLock { $0 }
                #expect(messages.count == 1)
                #expect(messages.first?.contains("\"fresh\"") == true)
                #expect(messages.allSatisfy { !$0.contains("\"stale\"") })
                #expect(await transport.sessionID == "fresh-session")
            }
        }

        @Test(
            "Reusing a completed request ID clears its stale completed authorization record",
            .timeLimit(.minutes(2)))
        func reusedRequestIDClearsStaleCompletedAuthorization() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost

            let base = ContinuousClock.now
            let clock = Mutex(base)
            let calls = Mutex(0)
            let secondEntered = Mutex(false)
            let (secondGate, releaseSecond) = AsyncStream<Void>.makeStream()
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                sessionIDWaitTimeout: .milliseconds(50),
                requestModifier: { _ in
                    let call = calls.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if call == 1 {
                        clock.withLock { $0 = $0.advanced(by: .seconds(5)) }
                    } else {
                        secondEntered.withLock { $0 = true }
                        for await _ in secondGate { break }
                        clock.withLock { $0 = $0.advanced(by: .seconds(2)) }
                    }
                })
            await transport.setClock { clock.withLock { $0 } }
            let response = response
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                sse("data: \(response)\n\n")
            }
            try await transport.connect()

            // First POST completes and populates completedAuthorizations["r1"].
            try await transport.send(request)
            let firstEnd = await transport.authorizationEnd(of: .string("r1"))
            #expect(firstEnd == base.advanced(by: .seconds(5)))

            // Start a second POST reusing "r1" and hold it inside requestModifier.
            let second = Task { [request] in try await transport.send(request) }
            #expect(await eventually { secondEntered.withLock { $0 } })

            // Inspect authorizationEnd without waiting: authorizations["r1"].lastEnded is nil
            // while call 2 is in progress, so any stale completedAuthorizations entry would leak here.
            let staleCheck = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await transport.authorizationEnd(of: .string("r1"))
            }
            #expect(await staleCheck.value == nil)

            releaseSecond.yield()
            releaseSecond.finish()
            try await second.value
            #expect(await transport.authorizationEnd(of: .string("r1")) == base.advanced(by: .seconds(7)))
            await transport.disconnect()
        }

        @Test(
            "Superseded POST unwinding endAuthorization does not disturb replacement's active waiter or intervals",
            .timeLimit(.minutes(2)))
        func supersededEndAuthorizationRespectsGenerationGuard() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost

            let base = ContinuousClock.now
            let clock = Mutex(base)
            let calls = Mutex(0)
            let firstEntered = Mutex(false)
            let secondEntered = Mutex(false)
            let (firstGate, releaseFirst) = AsyncStream<Void>.makeStream()
            let (secondGate, releaseSecond) = AsyncStream<Void>.makeStream()
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                sessionIDWaitTimeout: .milliseconds(50),
                requestModifier: { _ in
                    let call = calls.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if call == 1 {
                        firstEntered.withLock { $0 = true }
                        for await _ in firstGate { break }
                        clock.withLock { $0 = $0.advanced(by: .seconds(10)) }
                    } else {
                        secondEntered.withLock { $0 = true }
                        for await _ in secondGate { break }
                        clock.withLock { $0 = $0.advanced(by: .seconds(3)) }
                    }
                })
            await transport.setClock { clock.withLock { $0 } }
            let response = response
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                sse("data: \(response)\n\n")
            }
            try await transport.connect()

            // Start first POST (generation 1) and hold it inside requestModifier.
            let first = Task { [request] () -> String in
                do {
                    try await transport.send(request)
                    return "returned"
                } catch is CancellationError {
                    return "cancelled"
                } catch {
                    return "\(error)"
                }
            }
            #expect(await eventually { firstEntered.withLock { $0 } })

            // Supersede with second POST (generation 2) and hold it inside requestModifier too.
            let second = Task { [request] in try await transport.send(request) }
            #expect(await eventually { secondEntered.withLock { $0 } })

            // Park a waiter on generation 2's active authorization.
            let replacementWaiter = Task { await transport.authorizationEnd(of: .string("r1")) }
            #expect(await eventually { await transport.authorizationWaiterCount == 1 })

            // Unwind generation 1 while generation 2 is still active: its defer endAuthorization
            // must ignore generation 2's entry, keeping the waiter parked and intervals empty.
            releaseFirst.yield()
            releaseFirst.finish()
            let firstOutcome = try await finishes(within: .seconds(30)) { await first.value }
            #expect(firstOutcome == "cancelled")
            #expect(await transport.authorizationWaiterCount == 1)
            #expect(await transport.authorizationIntervalCount(for: .string("r1")) == 0)

            // Now let generation 2 finish and verify the waiter observes generation 2's end time.
            releaseSecond.yield()
            releaseSecond.finish()
            try await second.value
            let recordedEnd = try await finishes(within: .seconds(30)) { await replacementWaiter.value }
            #expect(recordedEnd == base.advanced(by: .seconds(13)))
            #expect(await transport.authorizationIntervalCount(for: .string("r1")) == 1)
            await transport.disconnect()
        }

        @Test("Repeated GET stream failures back off")
        func getStreamBacksOff() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: true)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if await requests.gets.count == 1 {
                    return sse("id: g1\nretry: 10\ndata: \n\n")
                }
                return sse("", status: 500)
            }
            try await transport.connect()
            try await Task.sleep(for: .seconds(2))
            await transport.disconnect()
            // Without backoff a 10 ms retry gives well over a hundred GETs.
            let count = await requests.gets.count
            #expect(count >= 3)
            #expect(count <= 15)
        }

        @Test("A GET resume refused with 400 is followed by a fresh GET", .timeLimit(.minutes(2)))
        func clearsLastEventIDAfter400() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: true)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if request.value(forHTTPHeaderField: "Last-Event-ID") != nil {
                    return sse("", status: 400)
                }
                return sse("id: g1\nretry: 10\ndata: \n\n")
            }
            try await transport.connect()
            await requests.waitFor(3, "GET")
            await transport.disconnect()
            let ids = await requests.gets.map { $0.value(forHTTPHeaderField: "Last-Event-ID") }
            #expect(ids.prefix(3) == [nil, "g1", nil])
        }

        @Test(
            "A GET stream that fails on a line over the limit reconnects without its Last-Event-ID",
            .timeLimit(.minutes(2)))
        func getStreamDropsEventIDAfterOversizedLine() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: true)
            let requests = RecordedRequests()
            // A resumption after g1 would replay the same line.
            let body =
                "id: g1\nretry: 10\ndata: \n\ndata: "
                + String(repeating: "a", count: ServerSentEventParser.maxLineLength) + "\n\n"
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return sse(body)
            }
            try await transport.connect()
            await requests.waitFor(2, "GET")
            await transport.disconnect()
            let ids = await requests.gets.map { $0.value(forHTTPHeaderField: "Last-Event-ID") }
            #expect(ids.prefix(2) == [nil, nil])
        }

        @Test("A 401 on the GET stream goes to the authorizer and the GET is retried", .timeLimit(.minutes(2)))
        func getStreamHandlesChallenge() async throws {
            let authorizer = ChallengeCountingAuthorizer()
            let (transport, key) = makeTransport(opensStandaloneStream: true, authorizer: authorizer)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer old" {
                    return sse("", status: 401, headers: ["WWW-Authenticate": #"Bearer error="invalid_token""#])
                }
                return sse("id: g1\nretry: 10000\ndata: \n\n")
            }
            try await transport.connect()
            await requests.waitFor(2, "GET")
            await transport.disconnect()
            let auth = await requests.gets.map { $0.value(forHTTPHeaderField: "Authorization") }
            #expect(authorizer.handledChallenges == [401])
            #expect(authorizer.sentAuthorizations == ["Bearer old"])
            #expect(auth.prefix(2) == ["Bearer old", "Bearer new"])
        }

        @Test(
            "A 202 without a body is quiet for a notification, not for a request or another content type",
            .timeLimit(.minutes(2)))
        func acceptedWithoutBodyIsQuiet() async throws {
            let handler = CapturingLogHandler()
            let (transport, key) = makeTransport(logger: Logger(label: "mcp.test.accepted") { _ in handler })
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = request.httpBodyStreamData().map { String(decoding: $0, as: UTF8.self) } ?? ""
                let accepted = body.contains("initialized") || body.contains("ping")
                let (status, fields) = accepted ? (202, [:]) : (200, ["Content-Type": "text/plain"])
                return (
                    HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!,
                    Data()
                )
            }
            try await transport.connect()
            // Streamable HTTP: a server that accepts a notification answers 202 with no body.
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(handler.messages.isEmpty)
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/progress","params":{}}"#.utf8))
            #expect(handler.messages == ["Unexpected content type: text/plain"])
            // A request is owed JSON or SSE: its 202 logs a warning and fast-fails with -32603.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#.utf8))
            #expect(
                handler.messages == [
                    "Unexpected content type: text/plain",
                    "Unexpected HTTP 202 Accepted for JSON-RPC request",
                ])
            let fastFail = try #require(try await firstMessage(transport))
            #expect(fastFail.contains(#""id":"p1""#) && fastFail.contains("-32603"))
            await transport.disconnect()
        }

        @Test(
            "POST processResponse and deliverErrorResponse enforce HTTP 202 and RFC 9110 media types end-to-end",
            .timeLimit(.minutes(2)))
        func postMediaTypeAndAcceptedHandlingEndToEnd() async throws {
            let handler = CapturingLogHandler()
            let (transport, key) = makeTransport(logger: Logger(label: "mcp.test.mediaType") { _ in handler })
            let jsonOK = #"{"jsonrpc":"2.0","id":"ok","result":{}}"#
            let sseOK = #"{"jsonrpc":"2.0","id":"upper-sse","result":{}}"#
            let rpcError = #"{"jsonrpc":"2.0","id":"err-upper","error":{"code":-32600,"message":"bad"}}"#

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = request.httpBodyStreamData().map { String(decoding: $0, as: UTF8.self) } ?? ""
                let make: (Int, String, String) -> (HTTPURLResponse, Data) = { status, ct, payload in
                    (
                        HTTPURLResponse(
                            url: endpoint, statusCode: status, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": ct])!,
                        Data(payload.utf8)
                    )
                }
                if body.contains("notif-202-json") {
                    return make(202, "application/json", jsonOK)
                }
                if body.contains("notif-202-sse") {
                    return make(202, "text/event-stream", "data: \(sseOK)\n\n")
                }
                if body.contains("req-202-json") {
                    return make(202, "application/json", jsonOK)
                }
                if body.contains("req-202-sse") {
                    return make(202, "text/event-stream", "data: \(sseOK)\n\n")
                }
                if body.contains("spoof-json-with-sse-param") {
                    return make(200, "application/json; x=text/event-stream", jsonOK)
                }
                if body.contains("spoof-plain-with-json-param") {
                    return make(200, "text/plain; x=application/json", jsonOK)
                }
                if body.contains("upper-json") {
                    return make(200, "  APPLICATION/JSON ; charset=utf-8", jsonOK)
                }
                if body.contains("upper-sse") {
                    return make(200, "\tTEXT/EVENT-STREAM ; charset=utf-8", "data: \(sseOK)\n\n")
                }
                if body.contains("err-spoof") {
                    return make(400, "text/plain; x=application/json", rpcError)
                }
                if body.contains("err-upper") {
                    return make(400, "APPLICATION/JSON; charset=utf-8", rpcError)
                }
                return make(200, "application/json", jsonOK)
            }

            try await transport.connect()
            let stream = await transport.receive()
            let received = Task<[String], Error> {
                var items: [String] = []
                for try await data in stream {
                    items.append(String(decoding: data, as: UTF8.self))
                }
                return items
            }

            // 1. HTTP 202 notifications with JSON or SSE Content-Type and non-empty bodies
            //    must be ignored quietly without yielding any message.
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notif-202-json"}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notif-202-sse"}"#.utf8))
            #expect(handler.messages.isEmpty)

            // 2. HTTP 202 reply with Content-Type: application/json or text/event-stream to a
            //    JSON-RPC request must not yield the 202 body, must log the 202-specific warning,
            //    and must immediately fail the request with a synthetic -32603 error so callers
            //    do not hang waiting for requestTimeout.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"req-202-json","method":"ping"}"#.utf8))
            #expect(handler.messages.last == "Unexpected HTTP 202 Accepted for JSON-RPC request")
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"req-202-sse","method":"ping"}"#.utf8))
            #expect(handler.messages.last == "Unexpected HTTP 202 Accepted for JSON-RPC request")

            // 3. Parameter-spoofed Content-Type on 200: `application/json; x=text/event-stream`
            //    parses as JSON (yielded); `text/plain; x=application/json` is rejected and
            //    immediately fails the request with a synthetic -32603 error.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"spoof-json-with-sse-param","method":"ping"}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"spoof-plain-with-json-param","method":"ping"}"#.utf8))
            #expect(handler.messages.last == "Unexpected content type: text/plain; x=application/json")

            // 4. Uppercase + OWS-padded Content-Type on 200 JSON and SSE both succeed.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"upper-json","method":"ping"}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"upper-sse","method":"ping"}"#.utf8))

            // 5. HTTP 400 error responses: parameter-spoofed text/plain throws HTTP error without
            //    yielding; uppercase APPLICATION/JSON delivers the JSON-RPC peer error body.
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"err-spoof","method":"ping"}"#.utf8))
            }
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"err-upper","method":"ping"}"#.utf8))

            await transport.disconnect()
            let items = try await received.value
            #expect(items.count == 7)
            #expect(items[0].contains(#""id":"req-202-json""#) && items[0].contains("-32603"))
            #expect(items[1].contains(#""id":"req-202-sse""#) && items[1].contains("-32603"))
            #expect(items[2] == jsonOK)
            #expect(
                items[3].contains(#""id":"spoof-plain-with-json-param""#)
                    && items[3].contains("-32603")
                    && items[3].contains("unexpected content type"))
            #expect(Array(items[4...]) == [jsonOK, sseOK, rpcError])
        }

        @Test(
            "HTTPClientTransport enforces POST exact-fill byte caps and streams 200 GET without Content-Type",
            .timeLimit(.minutes(2)))
        func postAndGetByteCapsAndExactFillBoundaries() async throws {
            let maxBytes = 256
            let key = UUID().uuidString
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [IsolatedMockURLProtocol.self]
            config.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            config.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: config,
                maximumMessageLength: maxBytes,
                opensStandaloneStream: true,
                sessionIDWaitTimeout: .zero,
                protocolVersion: Version.latestHandshake
            )

            // Build JSON responses whose UTF-8 byte lengths are exact `maxBytes` and `maxBytes + 1`.
            let exactPrefix = #"{"jsonrpc":"2.0","id":"exact","result":{"p":""#
            let exactSuffix = #""}}"#
            let exactPad = String(repeating: "a", count: maxBytes - exactPrefix.utf8.count - exactSuffix.utf8.count)
            let exactJSON = exactPrefix + exactPad + exactSuffix
            #expect(exactJSON.utf8.count == maxBytes)

            let overJSON = exactPrefix + exactPad + "b" + exactSuffix
            #expect(overJSON.utf8.count == maxBytes + 1)

            let errPrefix = #"{"jsonrpc":"2.0","id":"err-exact","error":{"code":-32600,"message":""#
            let errSuffix = #""}}"#
            let errPad = String(repeating: "e", count: maxBytes - errPrefix.utf8.count - errSuffix.utf8.count)
            let exactErrJSON = errPrefix + errPad + errSuffix
            #expect(exactErrJSON.utf8.count == maxBytes)

            let overErrJSON = errPrefix + errPad + "x" + errSuffix
            #expect(overErrJSON.utf8.count == maxBytes + 1)

            let getNotification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
            let getCount = Mutex(0)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let attempt = getCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if attempt == 1 {
                        // 200 GET with omitted Content-Type must stream events on both macOS and Linux.
                        return (
                            HTTPURLResponse(
                                url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            Data("data: \(getNotification)\n\n".utf8)
                        )
                    }
                    // Stop reconnect loop after first stream finishes.
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: nil)!,
                        Data()
                    )
                }
                let body = request.httpBodyStreamData().map { String(decoding: $0, as: UTF8.self) } ?? ""
                if body.contains(#""id":"exact""#) {
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!,
                        Data(exactJSON.utf8)
                    )
                }
                if body.contains(#""id":"over""#) {
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!,
                        Data(overJSON.utf8)
                    )
                }
                if body.contains(#""id":"err-exact""#) {
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 400, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!,
                        Data(exactErrJSON.utf8)
                    )
                }
                return (
                    HTTPURLResponse(
                        url: endpoint, statusCode: 400, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!,
                    Data(overErrJSON.utf8)
                )
            }

            try await transport.connect()
            let stream = await transport.receive()
            let received = Mutex<[String]>([])
            let reader = Task {
                for try await data in stream {
                    received.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
                }
            }

            // 1. Standalone 200 GET without Content-Type delivers its SSE notification.
            #expect(await eventually { received.withLock { $0.contains(getNotification) } })

            // 2. Exact-fill 200 JSON body succeeds; +1 byte fails with size limit error.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"exact","method":"ping"}"#.utf8))
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"over","method":"ping"}"#.utf8))
            }

            // 3. Exact-fill 400 JSON error body delivers peer error; +1 byte falls back to HTTPStatusError.
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"err-exact","method":"ping"}"#.utf8))
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"err-over","method":"ping"}"#.utf8))
            }

            #expect(await eventually {
                received.withLock { $0.contains(exactJSON) && $0.contains(exactErrJSON) }
            })
            await transport.disconnect()
            _ = try? await reader.value
            let snapshot = received.withLock { $0 }
            #expect(!snapshot.contains(overJSON))
            #expect(!snapshot.contains(overErrJSON))
        }

        @Test(
            "HTTP 200 GET with non-SSE Content-Type is rejected on both standalone and resumption streams",
            .timeLimit(.minutes(2)))
        func getEventStreamRejectsNonSSEContentType() async throws {
            // 1. Standalone GET: 200 with Content-Type: text/plain is rejected and cancels stream.
            do {
                let (transport, _) = makeTransport(opensStandaloneStream: false)
                try await transport.connect()
                defer { Task { await transport.disconnect() } }

                let (chunks, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
                defer { continuation.finish() }
                let task = URLSession.shared.dataTask(with: URL(string: "http://localhost/never")!)
                let completion = ResponseBody.Completion()
                let body = ResponseBody(
                    chunks: chunks,
                    task: task,
                    cancellation: ResponseBody.Cancellation(),
                    completion: completion)
                let reply = HTTPClientTransport.EventStreamReply(
                    stream: body,
                    statusCode: 200,
                    headers: ["Content-Type": "text/plain"],
                    sessionID: "should-not-adopt",
                    sentSessionID: nil)
                do {
                    try await transport.acceptStandaloneStream(reply)
                    Issue.record("Expected acceptStandaloneStream to reject 200 text/plain")
                } catch let error as MCPError {
                    guard case .internalError(let message) = error else {
                        Issue.record("Expected MCPError.internalError, got \(error)")
                        return
                    }
                    #expect(message?.contains("text/plain") == true)
                }
                #expect(completion.isCompleted)
                #expect(task.state == .canceling || task.state == .completed)
                #expect(await transport.sessionID == nil)
            }

            // 2. Resumption GET: 200 with Content-Type: text/plain stops resuming without
            //    yielding the body and synthesizes a -32603 stream-loss error for the request.
            do {
                let (transport, key) = makeTransport(opensStandaloneStream: false)
                let forged = #"{"jsonrpc":"2.0","id":"r-ct","result":{"forged":true}}"#
                let getCount = Locked(0)
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    if request.httpMethod == "GET" {
                        getCount.withLock { $0 += 1 }
                        return (
                            HTTPURLResponse(
                                url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "text/plain"])!,
                            Data("data: \(forged)\n\n".utf8)
                        )
                    }
                    // Initial POST returns an SSE stream with a priming event and closes before responding.
                    return sse("id: ev-1\nretry: 1\ndata: \n\n")
                }

                try await transport.connect()
                defer { Task { await transport.disconnect() } }
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"r-ct","method":"ping"}"#.utf8))
                let message = try #require(try await firstMessage(transport))
                #expect(getCount.withLock { $0 } == 1)
                #expect(!message.contains("forged"))
                #expect(message.contains(#""id":"r-ct""#) && message.contains("-32603"))
            }
        }

        @Test("A 401 on a POST gives the authorizer the Authorization the POST carried", .timeLimit(.minutes(2)))
        func postChallengePassesSentAuthorization() async throws {
            let authorizer = ChallengeCountingAuthorizer()
            let (transport, key) = makeTransport(authorizer: authorizer)
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer old" {
                    return sse("", status: 401, headers: ["WWW-Authenticate": #"Bearer error="invalid_token""#])
                }
                return sse("data: \(response)\n\n")
            }
            try await transport.connect()
            try await transport.send(request)
            #expect(try await firstMessage(transport) == response)
            #expect(authorizer.sentAuthorizations == ["Bearer old"])
            await transport.disconnect()
        }

        @Test("A 405 to a POST does not stop the GET stream of the session that follows", .timeLimit(.minutes(2)))
        func postMethodNotAllowedKeepsGetStream() async throws {
            let (transport, key) = makeTransport(opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(30))
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if request.httpMethod == "GET" { return sse("id: g1\nretry: 10000\ndata: \n\n") }
                let body = request.httpBodyStreamData().map { String(decoding: $0, as: UTF8.self) } ?? ""
                if body.contains("server/discover") {
                    return (
                        HTTPURLResponse(url: endpoint, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: [:])!,
                        Data()
                    )
                }
                if body.contains("notifications/initialized") {
                    return (
                        HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                        Data()
                    )
                }
                return (
                    HTTPURLResponse(
                        url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "s1"])!,
                    Data(#"{"jsonrpc":"2.0","id":"i1","result":{}}"#.utf8)
                )
            }
            try await transport.connect()
            // A handshake-only server refusing the sessionless discovery.
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"d1","method":"server/discover"}"#.utf8))
            }
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"i1","method":"initialize"}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            #expect(await requests.receivesGET(within: .seconds(10)))
            #expect(await requests.gets.first?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
            await transport.disconnect()
        }

        @Test(
            "A 404 on the GET stream stops the stream, and the next request reports the expiry",
            .timeLimit(.minutes(2)))
        func getNotFoundExpiresSession() async throws {
            let (messages, sink) = AsyncStream<String>.makeStream()
            let logger = Logger(label: "mcp.test.reliability") { _ in StreamingLogHandler(sink: sink) }
            let (transport, key) = makeTransport(opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(30), logger: logger)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                await requests.append(request)
                // The first GET ends at once; the server then forgets the session.
                let forgotten = await requests.gets.count >= 2
                if request.httpMethod == "POST" { return forgotten ? sse("", status: 404) : sse("data: \(response)\n\n") }
                return forgotten ? sse("", status: 404) : sse("id: g1\nretry: 10\ndata: \n\n")
            }
            try await transport.connect()
            try await transport.send(request)
            await requests.waitFor(2, "GET")
            let logged = try await finishes(within: .seconds(5)) {
                for await message in messages where message.contains("SSE connection error") { return message }
                return ""
            }
            #expect(logged?.contains("isSessionExpired: true") == true)
            // Without the fix the GET is retried within about 20 ms.
            try await Task.sleep(for: .milliseconds(500))
            #expect(await requests.gets.count == 2)
            // The next request carries the session and reports its expiry.
            #expect(await transport.sessionID == "s1")
            do {
                try await transport.send(request)
                Issue.record("Expected the session to have expired")
            } catch MCPError.transportError(let status as HTTPStatusError) {
                #expect(status.isSessionExpired)
            }
            #expect(await requests.all.last?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
            #expect(await transport.sessionID == nil)
            await transport.disconnect()
        }

        /// The reply to `initialize`, which starts session `s1`.
        func initializeReply() -> (HTTPURLResponse, Data) {
            (
                HTTPURLResponse(
                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "s1"])!,
                Data(#"{"jsonrpc":"2.0","id":"i1","result":{}}"#.utf8)
            )
        }

        @Test(
            "Concurrent POSTs on an expired session all report the expiry, and the GET stream stops",
            .timeLimit(.minutes(2)), arguments: [false, true])
        func concurrentPostsOnExpiredSession(withErrorBody: Bool) async throws {
            let (messages, sink) = AsyncStream<String>.makeStream()
            let logger = Logger(label: "mcp.test.reliability") { _ in StreamingLogHandler(sink: sink) }
            let (transport, key) = makeTransport(opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(30), logger: logger)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                // Without the stop, the GET stream reconnects after 10 s.
                if request.httpMethod == "GET" { return sse("id: g1\nretry: 10000\ndata: \n\n") }
                let body = request.httpBodyStreamData().map { String(decoding: $0, as: UTF8.self) } ?? ""
                if body.contains("notifications/initialized") {
                    return (
                        HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                        Data()
                    )
                }
                if body.contains("initialize") { return initializeReply() }
                // The server forgot the session; it answers once both calls are in flight.
                await requests.waitFor(4, "POST")
                guard withErrorBody else {
                    return (
                        HTTPURLResponse(url: endpoint, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!,
                        Data()
                    )
                }
                let id = body.contains(#""r1""#) ? "r1" : "r2"
                return (
                    HTTPURLResponse(
                        url: endpoint, statusCode: 404, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"jsonrpc":"2.0","id":"\#(id)","error":{"code":-32001,"message":"Session not found"}}"#.utf8)
                )
            }
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"i1","method":"initialize"}"#.utf8))
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            await requests.waitFor(1, "GET")

            let calls = ["r1", "r2"].map { id in
                Task { () -> String in
                    do {
                        try await transport.send(
                            Data(#"{"jsonrpc":"2.0","id":"\#(id)","method":"tools/call","params":{"name":"t"}}"#.utf8))
                        return "delivered"
                    } catch MCPError.transportError(let status as HTTPStatusError) {
                        return status.isSessionExpired ? "expired" : "\(status)"
                    } catch {
                        return "\(error)"
                    }
                }
            }
            for call in calls {
                #expect(await call.value == (withErrorBody ? "delivered" : "expired"))
            }
            let sent = await requests.all.filter { $0.httpMethod == "POST" }.dropFirst(2)
            #expect(sent.map { $0.value(forHTTPHeaderField: "Mcp-Session-Id") } == ["s1", "s1"])
            #expect(await transport.sessionID == nil)
            let stopped = try await finishes(within: .seconds(5)) {
                for await message in messages where message.contains("SSE retry loop exited") { return true }
                return false
            }
            #expect(stopped == true)
            #expect(await requests.gets.count == 1)
            await transport.disconnect()
        }

        @Test(
            "A 404 to a GET without the session ID does not end the session", .timeLimit(.minutes(2)))
        func getNotFoundWithoutSessionHeader() async throws {
            // The GET stream stops waiting for a session ID and goes out
            // without one; initialize assigns s1 before the GET's 404 arrives.
            let (transport, key) = makeTransport(opensStandaloneStream: true, sessionIDWaitTimeout: .milliseconds(50))
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                if request.httpMethod == "POST" {
                    await requests.waitFor(1, "GET")
                    return initializeReply()
                }
                guard await requests.gets.count == 1 else { return sse("id: g2\nretry: 10\ndata: \n\n") }
                let deadline = ContinuousClock.now + .seconds(5)
                while await transport.sessionID == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                return sse("", status: 404)
            }
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"i1","method":"initialize"}"#.utf8))
            // Reported as an expiry, the 404 would end the GET loop and the
            // session. The next GET follows the default 3 s retry interval.
            let deadline = ContinuousClock.now + .seconds(15)
            while await requests.gets.count < 2 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let gets = await requests.gets
            #expect(gets.count >= 2)
            #expect(gets.first?.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
            #expect(gets.dropFirst().first?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
            #expect(await transport.sessionID == "s1")
            await transport.disconnect()
        }

        @Test(
            "A CancellationError from the authorizer is thrown as is",
            .timeLimit(.minutes(2)),
            arguments: [
                ("prepare", "POST"), ("headers", "POST"), ("challenge", "POST"),
                ("challenge", "stateless POST"), ("challenge", "resumption GET"),
            ])
        func authorizerCancellation(stage: String, path: String) async throws {
            let stages: [String: CancellingAuthorizer.Stage] = [
                "prepare": .prepare, "headers": .headers, "challenge": .challenge,
            ]
            let (transport, key) = makeTransport(authorizer: CancellingAuthorizer(stages[stage]!))
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if path == "resumption GET", request.httpMethod == "POST" {
                    return sse("id: e1\nretry: 10\ndata: \n\n")
                }
                return sse("", status: 401, headers: ["WWW-Authenticate": #"Bearer error="invalid_token""#])
            }
            try await transport.connect()
            let message =
                path == "stateless POST"
                ? Data(
                    #"{"jsonrpc":"2.0","id":"r1","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                        .utf8)
                : request
            await #expect(throws: CancellationError.self) { try await transport.send(message) }
            await transport.disconnect()
        }

        @Test("A 401 on a response stream's resumption GET goes to the authorizer")
        func resumptionHandlesChallenge() async throws {
            let authorizer = ChallengeCountingAuthorizer()
            let (transport, key) = makeTransport(authorizer: authorizer)
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                if request.httpMethod == "POST" { return sse("id: e1\nretry: 10\ndata: \n\n") }
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer old" {
                    return sse("", status: 401)
                }
                return sse("id: e2\ndata: \(response)\n\n")
            }
            try await transport.connect()
            try await transport.send(request)
            #expect(try await firstMessage(transport) == response)
            #expect(authorizer.handledChallenges == [401])
            #expect(authorizer.sentAuthorizations == ["Bearer old"])
            await transport.disconnect()
        }

        @Test("An actor authorizer authorizes requests and answers challenges")
        func actorAuthorizer() async throws {
            let authorizer = RenewingActorAuthorizer()
            let (transport, key) = makeTransport(authorizer: authorizer)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                await requests.append(request)
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer old" {
                    return sse("", status: 401, headers: ["WWW-Authenticate": #"Bearer error="invalid_token""#])
                }
                return sse("id: e1\ndata: \(response)\n\n")
            }
            try await transport.connect()
            try await transport.send(request)
            #expect(try await firstMessage(transport) == response)

            let sent = await requests.all
            #expect(sent.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer old", "Bearer new"])
            let challenges = await authorizer.challenges
            #expect(challenges.count == 1)
            #expect(challenges.first?.statusCode == 401)
            #expect(challenges.first?.endpoint == endpoint)
            #expect(challenges.first?.operationKey == "tools/call slow")
            #expect(challenges.first?.sentAuthorization == "Bearer old")
            #expect(challenges.first?.value(forHeader: "www-authenticate") == #"Bearer error="invalid_token""#)
            #expect(await authorizer.responses == 2)
            await transport.disconnect()
        }

        @Test("An error from prepare fails the request", arguments: ["POST", "resumption GET"])
        func prepareErrorFailsRequest(path: String) async throws {
            // The POST of the resumption GET path prepares once, successfully.
            let authorizer = FailingPrepareAuthorizer(succeedingCalls: path == "POST" ? 0 : 1)
            let (transport, key) = makeTransport(authorizer: authorizer)
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                // The POST's stream ends without its response: the transport
                // resumes it with a GET.
                return sse("id: e1\nretry: 10\ndata: \n\n")
            }
            try await transport.connect()
            await #expect {
                try await transport.send(request)
            } throws: { error in
                guard case .transportError(let underlying) = error as? MCPError else { return false }
                return underlying is FailingPrepareAuthorizer.Failure
            }
            #expect(await requests.all.map(\.httpMethod) == (path == "POST" ? [] : ["POST"]))
            #expect(authorizer.prepareCalls == (path == "POST" ? 1 : 2))
            await transport.disconnect()
        }

        @Test(
            "disconnect() racing with requestModifier or authorizer throws MCPError.connectionClosed unwrapped",
            .timeLimit(.minutes(2)))
        func disconnectDuringAuthorizationThrowsConnectionClosedUnwrapped() async throws {
            struct CustomFailure: Error {}

            final class GatedAuth: HTTPClientAuthorizer, Sendable {
                enum GateStage: Sendable { case none, prepare, challenge }
                let maximumAuthorizationAttempts = 2
                let gateStage: GateStage
                let failHeaders: Bool
                let entered = Mutex(false)
                let headerCalls = Mutex(0)
                let gate: AsyncStream<Void>
                let release: AsyncStream<Void>.Continuation

                init(gateStage: GateStage = .none, failHeaders: Bool = false) {
                    self.gateStage = gateStage
                    self.failHeaders = failHeaders
                    let (stream, continuation) = AsyncStream<Void>.makeStream()
                    self.gate = stream
                    self.release = continuation
                }

                func prepare(for endpoint: URL, session: URLSession) async throws {
                    if gateStage == .prepare {
                        entered.withLock { $0 = true }
                        for await _ in gate { break }
                    }
                }

                func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
                    headerCalls.withLock { $0 += 1 }
                    if failHeaders { throw CustomFailure() }
                    return ["Authorization": "Bearer tok"]
                }

                func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
                    -> HTTPChallengeResult
                {
                    if gateStage == .challenge {
                        entered.withLock { $0 = true }
                        for await _ in gate { break }
                        return .retry
                    }
                    return .unhandled
                }
            }

            func makeCustomTransport(
                authorizer: (any HTTPClientAuthorizer)?,
                requestModifier: (@Sendable (inout URLRequest) async throws -> Void)?
            ) -> (HTTPClientTransport, String) {
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
                configuration.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
                let transport = HTTPClientTransport(
                    endpoint: endpoint, configuration: configuration, opensStandaloneStream: false,
                    sessionIDWaitTimeout: .milliseconds(50), protocolVersion: Version.latestHandshake,
                    authorizer: authorizer, requestModifier: requestModifier)
                return (transport, key)
            }

            // 1. disconnect() during requestModifier with authorizer (both request with ID and notification without ID)
            //    must throw MCPError.connectionClosed unwrapped (not MCPError.transportError(MCPError.connectionClosed)).
            let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
            for payload in [request, notification] {
                let authorizer = GatedAuth()
                let modifierEntered = Mutex(false)
                let (modifierGate, releaseModifier) = AsyncStream<Void>.makeStream()
                let (transport, key) = makeCustomTransport(
                    authorizer: authorizer,
                    requestModifier: { _ in
                        modifierEntered.withLock { $0 = true }
                        for await _ in modifierGate { break }
                    })
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in sse("", status: 202) }
                try await transport.connect()

                let sendTask = Task { try await transport.send(payload) }
                #expect(await eventually { modifierEntered.withLock { $0 } })
                await transport.disconnect()
                releaseModifier.finish()

                await #expect(throws: MCPError.connectionClosed) { try await sendTask.value }
                #expect(authorizer.headerCalls.withLock { $0 } == 0)
            }

            // 2. disconnect() during prepare() throws MCPError.connectionClosed unwrapped.
            do {
                let authorizer = GatedAuth(gateStage: .prepare)
                let modifierCalls = Locked(0)
                let (transport, key) = makeCustomTransport(
                    authorizer: authorizer,
                    requestModifier: { _ in modifierCalls.withLock { $0 += 1 } })
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in sse("", status: 202) }
                try await transport.connect()

                let sendTask = Task { [request] in try await transport.send(request) }
                #expect(await eventually { authorizer.entered.withLock { $0 } })
                await transport.disconnect()
                authorizer.release.finish()

                await #expect(throws: MCPError.connectionClosed) { try await sendTask.value }
                #expect(modifierCalls.withLock { $0 } == 0)
                #expect(authorizer.headerCalls.withLock { $0 } == 0)
            }

            // 3. disconnect() during handleChallenge() throws MCPError.connectionClosed unwrapped.
            do {
                let authorizer = GatedAuth(gateStage: .challenge)
                let (transport, key) = makeCustomTransport(authorizer: authorizer, requestModifier: nil)
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    sse("", status: 401, headers: ["WWW-Authenticate": "Bearer"])
                }
                try await transport.connect()

                let sendTask = Task { [request] in try await transport.send(request) }
                #expect(await eventually { authorizer.entered.withLock { $0 } })
                await transport.disconnect()
                authorizer.release.finish()

                await #expect(throws: MCPError.connectionClosed) { try await sendTask.value }
            }

            // 4. Racing disconnect() against send() with authorizer + requestModifier never double-wraps MCPError.
            for _ in 0..<20 {
                let authorizer = GatedAuth()
                let (transport, key) = makeCustomTransport(
                    authorizer: authorizer,
                    requestModifier: { _ in await Task.yield() })
                await IsolatedMockURLProtocol.setHandler(key: key) { [response] _ in
                    sse("data: \(response)\n\n")
                }
                try await transport.connect()

                let sendTask = Task { [request] in try await transport.send(request) }
                await Task.yield()
                await transport.disconnect()
                do {
                    try await sendTask.value
                } catch let error as MCPError {
                    #expect(error == .connectionClosed, "Expected unwrapped .connectionClosed, got \(error)")
                } catch {
                    // CancellationError or URLError(.cancelled) are also valid race outcomes.
                }
            }

            // 5. Genuine errors from requestModifier and authorizationHeaders remain wrapped in MCPError.transportError.
            do {
                let (transport, key) = makeCustomTransport(
                    authorizer: nil,
                    requestModifier: { _ in throw CustomFailure() })
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in sse("", status: 202) }
                try await transport.connect()
                await #expect {
                    try await transport.send(request)
                } throws: { error in
                    guard case .transportError(let underlying) = error as? MCPError else { return false }
                    return underlying is CustomFailure
                }
                await transport.disconnect()
            }
            do {
                let authorizer = GatedAuth(failHeaders: true)
                let (transport, key) = makeCustomTransport(authorizer: authorizer, requestModifier: nil)
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in sse("", status: 202) }
                try await transport.connect()
                await #expect {
                    try await transport.send(request)
                } throws: { error in
                    guard case .transportError(let underlying) = error as? MCPError else { return false }
                    return underlying is CustomFailure
                }
                await transport.disconnect()
            }
        }

        /// The error a request to an insecure endpoint fails with when the
        /// transport has an authorizer: as before the transport checked the
        /// endpoint itself, when the default `prepare(for:session:)` did.
        func isInsecureEndpointError(_ error: any Error) -> Bool {
            guard case .transportError(let underlying) = error as? MCPError else { return false }
            return (underlying as? OAuthAuthorizationError)?.code == .insecureEndpoint
        }

        // An authorizer can't skip the endpoint check, whether it keeps the
        // default prepare or implements one that does nothing.
        @Test(
            "The transport refuses an insecure endpoint before it calls the authorizer",
            .timeLimit(.minutes(2)),
            arguments: ["default prepare", "no-op prepare"], ["POST", "GET stream"])
        func insecureEndpointRefused(prepare: String, path: String) async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return sse("", status: 202)
            }
            let recording = NoOpPrepareAuthorizer()
            let authorizer: any HTTPClientAuthorizer = prepare == "default prepare" ? HeadersOnlyAuthorizer() : recording
            let (logs, sink) = AsyncStream<String>.makeStream()
            let transport = HTTPClientTransport(
                endpoint: URL(string: "http://example.com/mcp")!, configuration: configuration,
                opensStandaloneStream: path == "GET stream", sessionIDWaitTimeout: .milliseconds(50),
                protocolVersion: Version.latestHandshake,
                authorizer: authorizer,
                logger: Logger(label: "mcp.test.insecure") { _ in StreamingLogHandler(sink: sink) })
            try await transport.connect()
            if path == "POST" {
                await #expect {
                    try await transport.send(request)
                } throws: { isInsecureEndpointError($0) }
            } else {
                // The GET stream logs its failure and tries again later.
                for await message in logs where message.contains("SSE connection error") {
                    #expect(message.contains("MCP endpoint must use https or loopback http: http://example.com/mcp"))
                    break
                }
            }
            #expect(await requests.all.isEmpty)
            #expect(recording.calls == 0)
            await transport.disconnect()
        }

        // The token goes to the request's URL: a requestModifier that points a
        // request at cleartext http must not get a token sent there.
        @Test(
            "A request the requestModifier points at an insecure URL gets no token and is not sent",
            .timeLimit(.minutes(2)), arguments: ["POST", "GET stream"])
        func insecureModifiedURLRefused(path: String) async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await requests.append(request)
                return sse("", status: 202)
            }
            let authorizer = NoOpPrepareAuthorizer()
            let (logs, sink) = AsyncStream<String>.makeStream()
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: path == "GET stream",
                sessionIDWaitTimeout: .milliseconds(50), protocolVersion: Version.latestHandshake, authorizer: authorizer,
                requestModifier: { request in request.url = URL(string: "http://example.com/mcp") },
                logger: Logger(label: "mcp.test.insecure-modifier") { _ in StreamingLogHandler(sink: sink) })
            try await transport.connect()
            if path == "POST" {
                await #expect {
                    try await transport.send(request)
                } throws: { isInsecureEndpointError($0) }
            } else {
                for await message in logs where message.contains("SSE connection error") {
                    #expect(message.contains("MCP endpoint must use https or loopback http: http://example.com/mcp"))
                    break
                }
            }
            #expect(await requests.all.isEmpty)
            // The endpoint itself is secure, so prepare ran; the headers were
            // never asked for. (The GET stream may have tried again meanwhile.)
            #expect(authorizer.prepareCalls >= 1)
            #expect(authorizer.headerCalls == 0)
            await transport.disconnect()
        }

        // With no resource named by the configuration or the metadata, the
        // token is saved under the endpoint; a requestModifier that changes
        // the path must still find it.
        @Test("A requestModifier that changes the path keeps the token when the metadata names no resource")
        func pathChangingModifierKeepsToken() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let requests = RecordedRequests()
            await IsolatedMockURLProtocol.setHandler(key: key) { [response] request in
                await requests.append(request)
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer token-1" else {
                    return sse("", status: 401, headers: ["WWW-Authenticate": "Bearer"])
                }
                return sse("id: e1\ndata: \(response)\n\n")
            }
            let tokens = RecordingTokenClient()
            // MockDiscoveryClient's metadata names no resource.
            let authorizer = OAuthAuthorizer(
                configuration: .clientCredentials(
                    authentication: .clientSecretBasic(clientID: "client", clientSecret: "secret")),
                urlValidator: MockURLValidator(), discoveryClient: MockDiscoveryClient(), tokenEndpointClient: tokens,
                clientRegistrar: MockClientRegistrar(), authCodeFlow: MockAuthCodeFlow())
            let transport = HTTPClientTransport(
                endpoint: endpoint, configuration: configuration, opensStandaloneStream: false, authorizer: authorizer,
                requestModifier: { request in request.url = URL(string: "http://127.0.0.1:9/v2/rpc") })
            try await transport.connect()

            try await transport.send(request)
            #expect(try await firstMessage(transport) == response)
            #expect(tokens.calls.count == 1)
            #expect(await requests.all.map { $0.value(forHTTPHeaderField: "Authorization") } == [nil, "Bearer token-1"])
            await transport.disconnect()
        }

        @Test("The error of an insecure endpoint shows neither its password nor its query")
        func insecureEndpointErrorIsRedacted() async throws {
            let transport = HTTPClientTransport(
                endpoint: URL(string: "http://user:pw-secret@example.com/mcp?token=q-secret")!,
                configuration: .ephemeral, opensStandaloneStream: false, authorizer: HeadersOnlyAuthorizer())
            try await transport.connect()
            let error = await #expect(throws: MCPError.self) { try await transport.send(request) }
            for text in [String(describing: error), error?.localizedDescription ?? "", error?.errorDescription ?? ""] {
                #expect(!text.contains("pw-secret"), "\(text)")
                #expect(!text.contains("q-secret"), "\(text)")
                #expect(text.contains("http://example.com/mcp"), "\(text)")
            }
            await transport.disconnect()
        }
    }

    /// An actor conformer: its token changes after each challenge it answers.
    private actor RenewingActorAuthorizer: HTTPClientAuthorizer {
        nonisolated let maximumAuthorizationAttempts = 2
        private var token = "old"
        private(set) var challenges: [HTTPAuthorizationChallenge] = []
        private(set) var responses = 0

        func authorizationHeaders(for url: URL, method: String) -> [String: String] {
            ["Authorization": "Bearer \(token)"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            challenges.append(challenge)
            token = "new"
            return .retry
        }

        func didReceiveResponse(headers: [String: String], for url: URL) {
            responses += 1
        }
    }

    /// Fails every `prepare(for:session:)` after the first `succeedingCalls`.
    private final class FailingPrepareAuthorizer: HTTPClientAuthorizer, Sendable {
        struct Failure: Error {}

        let maximumAuthorizationAttempts = 1
        private let succeedingCalls: Int
        private let calls = Mutex(0)
        var prepareCalls: Int { calls.withLock { $0 } }

        init(succeedingCalls: Int) { self.succeedingCalls = succeedingCalls }

        func prepare(for endpoint: URL, session: URLSession) async throws {
            let call = calls.withLock { count in
                count += 1
                return count
            }
            if call > succeedingCalls { throw Failure() }
        }

        func authorizationHeaders(for url: URL, method: String) -> [String: String] {
            ["Authorization": "Bearer t"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            .unhandled
        }
    }

    /// Implements only the requirements without a default.
    private struct HeadersOnlyAuthorizer: HTTPClientAuthorizer {
        let maximumAuthorizationAttempts = 1

        func authorizationHeaders(for url: URL, method: String) -> [String: String] {
            ["Authorization": "Bearer t"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            .unhandled
        }
    }

    /// Implements `prepare(for:session:)` without checking the endpoint, and
    /// counts the calls to each of its methods.
    private final class NoOpPrepareAuthorizer: HTTPClientAuthorizer {
        let maximumAuthorizationAttempts = 1
        private let counts = Mutex<[String: Int]>([:])
        /// The calls to every method.
        var calls: Int { counts.withLock { $0.values.reduce(0, +) } }
        var prepareCalls: Int { counts.withLock { $0["prepare", default: 0] } }
        var headerCalls: Int { counts.withLock { $0["headers", default: 0] } }

        func prepare(for endpoint: URL, session: URLSession) async throws {
            counts.withLock { $0["prepare", default: 0] += 1 }
        }

        func authorizationHeaders(for url: URL, method: String) -> [String: String] {
            counts.withLock { $0["headers", default: 0] += 1 }
            return ["Authorization": "Bearer t"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) -> HTTPChallengeResult {
            counts.withLock { $0["challenge", default: 0] += 1 }
            return .unhandled
        }
    }

    extension URLRequest {
        /// The body of a request, which URLProtocol sees as a stream.
        fileprivate func httpBodyStreamData() -> Data? {
            if let httpBody { return httpBody }
            guard let stream = httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

#endif

#if swift(>=6.1)
    @Suite("HTTP client listen requests")
    struct HTTPClientListenTimeoutTests {
        @Test("A subscriptions/listen POST has a long idle timeout; other POSTs keep the session's")
        func listenTimeout() async throws {
            let key = UUID().uuidString
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [IsolatedMockURLProtocol.self]
            configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
            let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
            let timeouts = TimeoutLog()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                await timeouts.add(request.timeoutInterval)
                return (
                    HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: [:])!,
                    Data()
                )
            }
            let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
            try await transport.connect()
            try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            try await transport.send(
                Data(#"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{}}}"#.utf8))
            #expect(await timeouts.values == [60, HTTPClientTransport.listenIdleTimeout])
            await transport.disconnect()
        }

        enum Setup: CaseIterable {
            case unchanged, otherPropertyChanged, shorter, longer, system, modifierShorter, modifierLonger
            #if canImport(Darwin)
                case infinite  // swift-corelibs-foundation converts the timeout to `Int`
            #endif
        }

        enum Message: String, CaseIterable {
            case request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow"}}"#
            case notification = #"{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}"#
            // Decoded by `OutgoingMessage.decodeFallback`, not the scanner.
            case cancelled = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#
            case response = #"{"jsonrpc":"2.0","id":7,"result":{}}"#
            case errorResponse = #"{"jsonrpc":"2.0","id":7,"error":{"code":-32601,"message":"Method not found"}}"#
        }

        // `notificationIdleTimeout` is 1 second. The server never answers a message that should
        // time out, and answers the others after 2 seconds.
        @Test(
            "Only notifications and responses on the default timeout get the short one",
            .timeLimit(.minutes(2)), arguments: Setup.allCases, Message.allCases)
        func idleTimeout(setup: Setup, message: Message) async throws {
            var configuration = HTTPClientTransport.defaultConfiguration
            var modified: TimeInterval?
            var timesOut = message != .request
            switch setup {
            case .unchanged: break
            case .otherPropertyChanged: configuration.httpMaximumConnectionsPerHost = 8
            case .shorter: (configuration.timeoutIntervalForRequest, timesOut) = (1, true)
            case .longer: (configuration.timeoutIntervalForRequest, timesOut) = (90, false)
            case .system: (configuration, timesOut) = (.ephemeral, false)
            case .modifierShorter: (modified, timesOut) = (1, true)
            case .modifierLonger: (modified, timesOut) = (90, false)
            #if canImport(Darwin)
                case .infinite: (configuration.timeoutIntervalForRequest, timesOut) = (.infinity, false)
            #endif
            }

            let (listener, port) = try LoopbackTCP.bindListener()
            let (serverEnd, serverEndContinuation) = AsyncStream<Void>.makeStream()
            Thread { [timesOut] in
                let connection = LoopbackTCP.acceptConnection(on: listener)
                var buffer = [UInt8](repeating: 0, count: 4096)
                if !timesOut, LoopbackTCP.readOnce(connection, into: &buffer, count: buffer.count) > 0 {
                    Thread.sleep(forTimeInterval: 2)
                    LoopbackTCP.writeAll(
                        Data("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                        to: connection)
                }
                while LoopbackTCP.readOnce(connection, into: &buffer, count: buffer.count) > 0 {}
                _ = close(connection)
                serverEndContinuation.finish()
            }.start()

            let transport = HTTPClientTransport(
                endpoint: URL(string: "http://127.0.0.1:\(port)/mcp")!, configuration: configuration,
                opensStandaloneStream: false,
                requestModifier: { [modified] in if let modified { $0.timeoutInterval = modified } })
            var error: (any Swift.Error)?
            do {
                try await transport.connect()
                try await HTTPClientTransport.$notificationIdleTimeout.withValue(1) {
                    try await transport.send(Data(message.rawValue.utf8))
                }
            } catch let caught { error = caught }
            if timesOut {
                #expect((error as? URLError)?.code == .timedOut, "\(String(describing: error))")
            } else {
                #expect(error == nil)
            }

            await transport.disconnect()
            LoopbackTCP.wakeListener(onPort: port)  // if the client never connected
            for await _ in serverEnd {}
            _ = close(listener)
        }
    }

    private actor TimeoutLog {
        private(set) var values: [TimeInterval] = []
        func add(_ value: TimeInterval) { values.append(value) }
    }

    // The server uses POSIX sockets directly.
    #if !os(Windows)
        @Suite("HTTP client SSE EOF keep-alive and concurrency", .timeLimit(.minutes(2)))
        struct HTTPClientSSEKeepAliveAndConcurrencyTests {
            /// Persistent HTTP/1.1 keep-alive server that serves chunked `text/event-stream`
            /// responses to sequential POSTs on the same TCP connection and counts accepted sockets.
            private final class KeepAliveSSEServer: Sendable {
                private struct State {
                    var acceptedConnections = 0
                    var requestsHandled = 0
                    var stopped = false
                    var activeConnections: Set<Int32> = []
                }

                let port: Int
                var endpoint: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }
                private let listener: Int32
                private let eofDelayMicroseconds: useconds_t
                private let state = Mutex(State())

                var acceptedConnections: Int { state.withLock { $0.acceptedConnections } }
                var requestsHandled: Int { state.withLock { $0.requestsHandled } }

                init(eofDelayMicroseconds: useconds_t = 0) throws {
                    let (socket, assignedPort) = try LoopbackTCP.bindListener()
                    self.listener = socket
                    self.port = assignedPort
                    self.eofDelayMicroseconds = eofDelayMicroseconds
                    let thread = Thread { [self] in acceptLoop() }
                    thread.start()
                }

                func stop() {
                    let shouldWake = state.withLock { s -> Bool in
                        if s.stopped { return false }
                        s.stopped = true
                        for fd in s.activeConnections {
                            _ = shutdown(fd, Int32(SHUT_RDWR))
                        }
                        return true
                    }
                    guard shouldWake else { return }
                    LoopbackTCP.wakeListener(onPort: port)
                }

                private func acceptLoop() {
                    defer { _ = close(listener) }
                    while !state.withLock({ $0.stopped }) {
                        let conn = LoopbackTCP.acceptConnection(on: listener)
                        guard conn >= 0 else { break }
                        let accepted = state.withLock { s -> Bool in
                            guard !s.stopped else { return false }
                            s.acceptedConnections += 1
                            s.activeConnections.insert(conn)
                            return true
                        }
                        guard accepted else {
                            _ = close(conn)
                            break
                        }
                        let worker = Thread { [self] in handleConnection(conn) }
                        worker.start()
                    }
                }

                private func handleConnection(_ conn: Int32) {
                    defer {
                        _ = state.withLock { $0.activeConnections.remove(conn) }
                        _ = close(conn)
                    }
                    var buffer = Data()
                    var readBuf = [UInt8](repeating: 0, count: 4096)
                    let separator = Data("\r\n\r\n".utf8)
                    while !state.withLock({ $0.stopped }) {
                        while buffer.range(of: separator) == nil {
                            let n = LoopbackTCP.readOnce(conn, into: &readBuf, count: readBuf.count)
                            guard n > 0 else { return }
                            buffer.append(contentsOf: readBuf[..<n])
                        }
                        let headEnd = buffer.range(of: separator)!
                        let headText = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self)
                        let contentLength = headText
                            .split(separator: "\r\n")
                            .compactMap { line -> Int? in
                                guard let colon = line.firstIndex(of: ":") else { return nil }
                                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                                guard name == "content-length" else { return nil }
                                return Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                            }
                            .first ?? 0
                        let bodyEnd = headEnd.upperBound + contentLength
                        while buffer.count < bodyEnd {
                            let n = LoopbackTCP.readOnce(
                                conn, into: &readBuf, count: min(readBuf.count, bodyEnd - buffer.count))
                            guard n > 0 else { return }
                            buffer.append(contentsOf: readBuf[..<n])
                        }
                        let requestBody = Data(buffer[headEnd.upperBound..<bodyEnd])
                        buffer.removeSubrange(..<bodyEnd)

                        let reqNumber = state.withLock { s -> Int in
                            s.requestsHandled += 1
                            return s.requestsHandled
                        }
                        let idToken: String =
                            if let scanned = TopLevelJSONScanner.scan(requestBody), let id = scanned.id {
                                String(decoding: MCPJSON.encodeID(id), as: UTF8.self)
                            } else {
                                "\(reqNumber)"
                            }
                        let eventPayload = "data: {\"jsonrpc\":\"2.0\",\"id\":\(idToken),\"result\":{\"seq\":\(reqNumber)}}\n\n"
                        let payloadBytes = Data(eventPayload.utf8)
                        let header =
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n"
                        let chunkFrame = "\(String(payloadBytes.count, radix: 16))\r\n"
                        let firstWrite = Data(header.utf8) + Data(chunkFrame.utf8) + payloadBytes + Data("\r\n".utf8)
                        guard LoopbackTCP.writeAll(firstWrite, to: conn) else { return }
                        if eofDelayMicroseconds > 0 {
                            usleep(eofDelayMicroseconds)
                        }
                        guard LoopbackTCP.writeAll(Data("0\r\n\r\n".utf8), to: conn) else { return }
                    }
                }
            }

            private final class SSEBehaviorURLProtocol: URLProtocol {
                struct Behavior: Sendable {
                    let chunks: [Data]
                    let finishStream: Bool
                    let onStop: @Sendable () -> Void
                }

                private static let behaviors = Mutex<[String: Behavior]>([:])
                private let activeKey = Mutex<String?>(nil)
                private let stop = URLProtocolStop()

                static func register(_ behavior: Behavior) -> (url: URL, key: String) {
                    let key = UUID().uuidString
                    behaviors.withLock { $0[key] = behavior }
                    return (URL(string: "http://127.0.0.1/\(key)")!, key)
                }

                static func unregister(_ key: String) {
                    _ = behaviors.withLock { $0.removeValue(forKey: key) }
                }

                override class func canInit(with request: URLRequest) -> Bool { true }
                override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

                override func startLoading() {
                    guard let url = request.url else { return }
                    let key = url.lastPathComponent
                    activeKey.withLock { $0 = key }
                    guard let behavior = Self.behaviors.withLock({ $0[key] }) else { return }
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"])!
                    stop.ifLoading(self) { [self] in
                        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    }
                    for chunk in behavior.chunks {
                        stop.ifLoading(self) { [self] in
                            client?.urlProtocol(self, didLoad: chunk)
                        }
                    }
                    if behavior.finishStream {
                        stop.ifLoading(self) { [self] in
                            client?.urlProtocolDidFinishLoading(self)
                        }
                    }
                }

                override func stopLoading() {
                    stop.stop()
                    guard let key = activeKey.withLock({ $0 }) else { return }
                    let onStop = Self.behaviors.withLock { $0[key]?.onStop }
                    onStop?()
                }
            }

            @Test("POST SSE EOF lets URLSession reuse HTTP/1.1 keep-alive connection across sequential requests", arguments: [0, 10_000])
            func sseEOFPreservesKeepAlive(eofDelayMicroseconds: UInt32) async throws {
                let server = try KeepAliveSSEServer(eofDelayMicroseconds: eofDelayMicroseconds)
                defer { server.stop() }

                let configuration = HTTPClientTransport.defaultConfiguration
                let transport = HTTPClientTransport(
                    endpoint: server.endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false
                )
                await transport.setSSEEOFGraceTimeout(.seconds(5))
                try await transport.connect()

                let received = Mutex<[Data]>([])
                let reader = Task {
                    for try await message in await transport.receive() {
                        received.withLock { $0.append(message) }
                    }
                }
                defer { reader.cancel() }

                for i in 1...3 {
                    let request = Data(#"{"jsonrpc":"2.0","id":\#(i),"method":"ping"}"#.utf8)
                    try await transport.send(request)
                }

                #expect(await eventually { received.withLock { $0.count } == 3 })
                #expect(server.requestsHandled == 3)
                #expect(server.acceptedConnections == 1)

                await transport.disconnect()
                _ = try? await reader.value
            }

            @Test("Hung POST SSE stream after awaited response cancels after sseEOFGraceTimeout")
            func sseHungStreamCancelsAfterGraceTimeout() async throws {
                let stopCount = Mutex(0)
                let (url, key) = SSEBehaviorURLProtocol.register(
                    .init(
                        chunks: [Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n".utf8)],
                        finishStream: false,
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { SSEBehaviorURLProtocol.unregister(key) }

                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SSEBehaviorURLProtocol.self]
                let transport = HTTPClientTransport(
                    endpoint: url, configuration: configuration, opensStandaloneStream: false)
                try await transport.connect()

                let received = Mutex<[Data]>([])
                let reader = Task {
                    for try await message in await transport.receive() {
                        received.withLock { $0.append(message) }
                    }
                }
                defer { reader.cancel() }

                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))

                #expect(await eventually { received.withLock { $0.count } == 1 })
                #expect(await eventually { stopCount.withLock { $0 } == 1 })

                await transport.disconnect()
                _ = try? await reader.value
            }

            @Test("Trailing SSE event after awaited response cancels open stream without delivering extra event")
            func sseTrailingEventCancelsOpenStream() async throws {
                let stopCount = Mutex(0)
                let (url, key) = SSEBehaviorURLProtocol.register(
                    .init(
                        chunks: [
                            Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n".utf8),
                            Data("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/extra\"}\n\n".utf8),
                        ],
                        finishStream: false,
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { SSEBehaviorURLProtocol.unregister(key) }

                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SSEBehaviorURLProtocol.self]
                let transport = HTTPClientTransport(
                    endpoint: url, configuration: configuration, opensStandaloneStream: false)
                // Exceed the suite's 2-minute time limit so this test fails if trailing-event
                // cancellation ever falls back to `drainTimer`.
                await transport.setSSEEOFGraceTimeout(.seconds(180))
                try await transport.connect()

                let received = Mutex<[Data]>([])
                let reader = Task {
                    for try await message in await transport.receive() {
                        received.withLock { $0.append(message) }
                    }
                }
                defer { reader.cancel() }

                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                #expect(await eventually { received.withLock { $0.count } == 1 })
                #expect(await eventually { stopCount.withLock { $0 } == 1 })

                await transport.disconnect()
                _ = try? await reader.value
                #expect(received.withLock { $0.count } == 1)
            }

            @Test("disconnect() aborts processSSE EOF drain promptly without waiting for sseEOFGraceTimeout")
            func sseEOFDrainAbortsPromptlyOnDisconnect() async throws {
                let stopCount = Mutex(0)
                let (url, key) = SSEBehaviorURLProtocol.register(
                    .init(
                        chunks: [Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n".utf8)],
                        finishStream: false,
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { SSEBehaviorURLProtocol.unregister(key) }

                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SSEBehaviorURLProtocol.self]
                let transport = HTTPClientTransport(
                    endpoint: url, configuration: configuration, opensStandaloneStream: false)
                // Exceed the suite's 2-minute time limit so this test fails if disconnect()
                // fails to abort the EOF drain and falls back to `drainTimer`.
                await transport.setSSEEOFGraceTimeout(.seconds(180))
                let drainEntered = AsyncStream<Void>.makeStream()
                defer { drainEntered.continuation.finish() }
                await transport.setSSEEOFDrainHooks(.init(onEnterDrain: {
                    drainEntered.continuation.yield()
                }))
                try await transport.connect()

                let delivered = AsyncStream<Data>.makeStream()
                let reader = Task {
                    for try await message in await transport.receive() {
                        delivered.continuation.yield(message)
                    }
                    delivered.continuation.finish()
                }
                defer { reader.cancel() }

                let sendTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                }
                defer { sendTask.cancel() }

                var deliveredIterator = delivered.stream.makeAsyncIterator()
                let first = await deliveredIterator.next()
                #expect(first != nil)
                var drainIterator = drainEntered.stream.makeAsyncIterator()
                #expect(await drainIterator.next() != nil)
                // The response has been delivered while the open SSE stream is parked in the EOF drain.
                #expect(await transport.hasInFlightPost(for: .number(1)))
                #expect(stopCount.withLock { $0 } == 0)

                await transport.disconnect()

                let sendOutcome = await outcome(within: .seconds(30)) { try await sendTask.value }
                #expect(!sendOutcome.didTimeOut, "disconnect() stalled during processSSE EOF drain")
                #expect(await eventually { stopCount.withLock { $0 } == 1 })
                #expect(!(await transport.hasInFlightPost(for: .number(1))))
                _ = try? await reader.value
            }

            @Test("Caller task cancellation aborts processSSE EOF drain promptly without waiting for sseEOFGraceTimeout")
            func sseEOFDrainAbortsPromptlyOnCallerCancellation() async throws {
                let stopCount = Mutex(0)
                let (url, key) = SSEBehaviorURLProtocol.register(
                    .init(
                        chunks: [Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n".utf8)],
                        finishStream: false,
                        onStop: { stopCount.withLock { $0 += 1 } }
                    ))
                defer { SSEBehaviorURLProtocol.unregister(key) }

                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SSEBehaviorURLProtocol.self]
                let transport = HTTPClientTransport(
                    endpoint: url, configuration: configuration, opensStandaloneStream: false)
                // Exceed the suite's 2-minute time limit so this test fails if caller cancellation
                // fails to abort the EOF drain and falls back to `drainTimer`.
                await transport.setSSEEOFGraceTimeout(.seconds(180))
                let drainEntered = AsyncStream<Void>.makeStream()
                defer { drainEntered.continuation.finish() }
                await transport.setSSEEOFDrainHooks(.init(onEnterDrain: {
                    drainEntered.continuation.yield()
                }))
                try await transport.connect()

                let delivered = AsyncStream<Data>.makeStream()
                let reader = Task {
                    for try await message in await transport.receive() {
                        delivered.continuation.yield(message)
                    }
                    delivered.continuation.finish()
                }
                defer { reader.cancel() }

                let sendTask = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                }
                defer { sendTask.cancel() }

                var deliveredIterator = delivered.stream.makeAsyncIterator()
                let first = await deliveredIterator.next()
                #expect(first != nil)
                var drainIterator = drainEntered.stream.makeAsyncIterator()
                #expect(await drainIterator.next() != nil)
                // The response has been delivered while the open SSE stream is parked in the EOF drain.
                #expect(await transport.hasInFlightPost(for: .number(1)))
                #expect(stopCount.withLock { $0 } == 0)

                sendTask.cancel()

                let sendOutcome = await outcome(within: .seconds(30)) { try await sendTask.value }
                #expect(!sendOutcome.didTimeOut, "Caller task cancellation stalled during processSSE EOF drain")
                #expect(await eventually { stopCount.withLock { $0 } == 1 })
                #expect(!(await transport.hasInFlightPost(for: .number(1))))

                await transport.disconnect()
                _ = try? await reader.value
            }

            @Test("Pre-drain check skips EOF drain and cancels stream immediately on cancel or disconnect")
            func ssePreDrainCheckSkipsDrainOnCancelAndDisconnect() async throws {
                for triggerDisconnect in [false, true] {
                    let stopCount = Mutex(0)
                    let (url, key) = SSEBehaviorURLProtocol.register(
                        .init(
                            chunks: [Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n".utf8)],
                            finishStream: false,
                            onStop: { stopCount.withLock { $0 += 1 } }
                        ))
                    defer { SSEBehaviorURLProtocol.unregister(key) }

                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.protocolClasses = [SSEBehaviorURLProtocol.self]
                    let transport = HTTPClientTransport(
                        endpoint: url, configuration: configuration, opensStandaloneStream: false)
                    await transport.setSSEEOFGraceTimeout(.seconds(180))

                    let beforeDrainEntered = AsyncStream<Void>.makeStream()
                    let beforeDrainRelease = AsyncStream<Void>.makeStream()
                    let drainEnteredCount = Mutex(0)
                    defer {
                        beforeDrainEntered.continuation.finish()
                        beforeDrainRelease.continuation.finish()
                    }
                    await transport.setSSEEOFDrainHooks(.init(
                        onBeforeDrain: {
                            beforeDrainEntered.continuation.yield()
                            for await _ in beforeDrainRelease.stream { break }
                        },
                        onEnterDrain: {
                            drainEnteredCount.withLock { $0 += 1 }
                        }
                    ))
                    try await transport.connect()

                    let delivered = AsyncStream<Data>.makeStream()
                    let reader = Task {
                        for try await message in await transport.receive() {
                            delivered.continuation.yield(message)
                        }
                        delivered.continuation.finish()
                    }
                    defer { reader.cancel() }

                    let sendTask = Task {
                        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                    }
                    defer { sendTask.cancel() }

                    var deliveredIterator = delivered.stream.makeAsyncIterator()
                    #expect(await deliveredIterator.next() != nil)
                    var beforeDrainIterator = beforeDrainEntered.stream.makeAsyncIterator()
                    #expect(await beforeDrainIterator.next() != nil)

                    if triggerDisconnect {
                        await transport.disconnect()
                    } else {
                        sendTask.cancel()
                    }
                    beforeDrainRelease.continuation.finish()

                    let sendOutcome = await outcome(within: .seconds(30)) { try await sendTask.value }
                    #expect(!sendOutcome.didTimeOut)
                    #expect(drainEnteredCount.withLock { $0 } == 0)
                    #expect(await eventually { stopCount.withLock { $0 } == 1 })
                    #expect(!(await transport.hasInFlightPost(for: .number(1))))

                    if !triggerDisconnect {
                        await transport.disconnect()
                    }
                    _ = try? await reader.value
                }
            }

            @Test("De-isolated concurrent sends handle cancellation, duplicate-ID superseding, and disconnect safely")
            func concurrentDeisolatedSendCancelAndDisconnect() async throws {
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
                let endpoint = URL(string: "http://127.0.0.1:9/mcp")!

                let cancelGate = AsyncStream<Void>.makeStream()
                let disconnectGate = AsyncStream<Void>.makeStream()
                let supersedeGate = AsyncStream<Void>.makeStream()
                defer {
                    cancelGate.continuation.finish()
                    disconnectGate.continuation.finish()
                    supersedeGate.continuation.finish()
                }
                let stalledEntered = AsyncStream<Void>.makeStream()
                let supersedeCalls = Mutex(0)
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = request.httpBodyStreamData() ?? Data()
                    let scanned = TopLevelJSONScanner.scan(body)
                    let id = scanned?.id

                    if id == .string("stall-cancel") {
                        stalledEntered.continuation.yield()
                        for await _ in cancelGate.stream { break }
                    } else if id == .string("stall-disconnect") {
                        stalledEntered.continuation.yield()
                        for await _ in disconnectGate.stream { break }
                    } else if id == .string("stall-supersede") {
                        let call = supersedeCalls.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        if call == 1 {
                            stalledEntered.continuation.yield()
                            for await _ in supersedeGate.stream { break }
                        }
                        let responseJSON = #"{"jsonrpc":"2.0","id":"stall-supersede","result":{"attempt":\#(call)}}"#
                        return (
                            HTTPURLResponse(
                                url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "application/json"])!,
                            Data(responseJSON.utf8)
                        )
                    }

                    let idToken = id.map { String(decoding: MCPJSON.encodeID($0), as: UTF8.self) } ?? "null"
                    let responseJSON = #"{"jsonrpc":"2.0","id":\#(idToken),"result":{"ok":true}}"#
                    if case .number(let n) = id, n.isMultiple(of: 2) {
                        return (
                            HTTPURLResponse(
                                url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "text/event-stream"])!,
                            Data("data: \(responseJSON)\n\n".utf8)
                        )
                    }
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!,
                        Data(responseJSON.utf8)
                    )
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
                try await transport.connect()

                let receivedByID = Mutex<[ID: String]>([:])
                let reader = Task {
                    for try await message in await transport.receive() {
                        if let id = HTTPClientTransport.answeredRequestID(in: message) {
                            let text = String(decoding: message, as: UTF8.self)
                            receivedByID.withLock { $0[id] = text }
                        }
                    }
                }
                defer { reader.cancel() }

                // Start one request to cancel via abandonRequest, one to end via disconnect,
                // and one to supersede via a duplicate request ID.
                let cancelledSend = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"stall-cancel","method":"ping"}"#.utf8))
                }
                let disconnectedSend = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"stall-disconnect","method":"ping"}"#.utf8))
                }
                let supersededFirstSend = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"stall-supersede","method":"ping"}"#.utf8))
                }
                defer {
                    cancelledSend.cancel()
                    disconnectedSend.cancel()
                    supersededFirstSend.cancel()
                }
                var enteredCount = 0
                for await _ in stalledEntered.stream {
                    enteredCount += 1
                    if enteredCount == 3 { break }
                }

                // Send a second request with the same ID "stall-supersede": the first fails with
                // cancellation while the second succeeds and delivers its response.
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":"stall-supersede","method":"ping"}"#.utf8))
                let supersedeOutcome = await outcome(within: .seconds(30)) { try await supersededFirstSend.value }
                #expect(!supersedeOutcome.didTimeOut)
                let supersedeCancelled =
                    supersedeOutcome.error is CancellationError
                    || (supersedeOutcome.error as? URLError)?.code == .cancelled
                #expect(supersedeCancelled, "Expected cancellation error, got \(String(describing: supersedeOutcome.error))")

                // While the remaining two are stalled, execute 16 concurrent fast JSON + SSE sends off-actor.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for i in 1...16 {
                        group.addTask {
                            try await transport.send(Data(#"{"jsonrpc":"2.0","id":\#(i),"method":"ping"}"#.utf8))
                        }
                    }
                    try await group.waitForAll()
                }

                // Cancel the first stalled request via abandonRequest while its handler is still gated.
                await transport.abandonRequest(.string("stall-cancel"))
                let cancelOutcome = await outcome(within: .seconds(30)) { try await cancelledSend.value }
                #expect(!cancelOutcome.didTimeOut)
                let abandonedCancelled =
                    cancelOutcome.error is CancellationError
                    || (cancelOutcome.error as? URLError)?.code == .cancelled
                #expect(abandonedCancelled, "Expected cancellation error, got \(String(describing: cancelOutcome.error))")
                #expect(!(await transport.hasInFlightPost(for: .string("stall-cancel"))))

                // Disconnect ends the second stalled request promptly while its handler is still gated.
                await transport.disconnect()
                let disconnectOutcome = await outcome(within: .seconds(30)) { try await disconnectedSend.value }
                #expect(!disconnectOutcome.didTimeOut && disconnectOutcome.error != nil)
                cancelGate.continuation.finish()
                disconnectGate.continuation.finish()
                supersedeGate.continuation.finish()

                _ = try? await reader.value
                let delivered = receivedByID.withLock { $0 }
                for i in 1...16 {
                    #expect(delivered[.number(i)] != nil, "Missing concurrent response \(i)")
                }
                #expect(delivered[.string("stall-supersede")]?.contains(#""attempt":2"#) == true)
                #expect(supersedeCalls.withLock { $0 } == 2)
                #expect(delivered[.string("stall-cancel")] == nil)
                #expect(delivered[.string("stall-disconnect")] == nil)
            }

            @Test("Already-cancelled send() transmits no POST and does not supersede a live in-flight request")
            func preCancelledSendDoesNotTransmitOrSupersede() async throws {
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
                let endpoint = URL(string: "http://127.0.0.1:9/mcp")!

                let liveEntered = AsyncStream<Void>.makeStream()
                let liveRelease = AsyncStream<Void>.makeStream()
                defer { liveRelease.continuation.finish() }
                let requestCount = Mutex(0)
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    requestCount.withLock { $0 += 1 }
                    liveEntered.continuation.yield()
                    for await _ in liveRelease.stream { break }
                    return (
                        HTTPURLResponse(
                            url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"])!,
                        Data(#"{"jsonrpc":"2.0","id":"live-1","result":{"ok":true}}"#.utf8)
                    )
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
                try await transport.connect()

                let received = Mutex<[Data]>([])
                let reader = Task {
                    for try await message in await transport.receive() {
                        received.withLock { $0.append(message) }
                    }
                }
                defer { reader.cancel() }

                let liveSend = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"live-1","method":"ping"}"#.utf8))
                }
                defer { liveSend.cancel() }
                for await _ in liveEntered.stream { break }

                // Cancelled request with the same ID must fail with CancellationError without
                // hitting the network or cancelling the live in-flight request.
                let preCancelledRequest = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"live-1","method":"ping"}"#.utf8))
                }
                await #expect(throws: CancellationError.self) {
                    try await preCancelledRequest.value
                }

                // Cancelled notification must also fail with CancellationError without transmitting.
                let preCancelledNotification = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                }
                await #expect(throws: CancellationError.self) {
                    try await preCancelledNotification.value
                }

                #expect(requestCount.withLock { $0 } == 1)

                liveRelease.continuation.finish()
                try await liveSend.value
                #expect(await eventually { received.withLock { $0.count } == 1 })

                await transport.disconnect()
                _ = try? await reader.value
            }

            @Test(
                "Cancellation during SSE event delivery throws CancellationError without yielding or committing initialize session",
                .timeLimit(.minutes(2)))
            func cancellationDuringSSEEventThrowsAndDoesNotCommitInitialize() async throws {
                final class CancelOnStoredEventIDHandler: LogHandler, Sendable {
                    private let state = Mutex<(metadata: Logger.Metadata, logLevel: Logger.Level)>(([:], .debug))
                    var metadata: Logger.Metadata {
                        get { state.withLock { $0.metadata } }
                        set { state.withLock { $0.metadata = newValue } }
                    }
                    var logLevel: Logger.Level {
                        get { state.withLock { $0.logLevel } }
                        set { state.withLock { $0.logLevel = newValue } }
                    }
                    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
                        get { state.withLock { $0.metadata[key] } }
                        set { state.withLock { $0.metadata[key] = newValue } }
                    }
                    func log(event: LogEvent) {
                        guard "\(event.message)" == "Stored event ID for resumability" else { return }
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }

                let testURL = URL(string: "http://127.0.0.1:9/mcp")!
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]

                let sseBody =
                    "id: e1\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"serverInfo\":{\"name\":\"srv\",\"version\":\"1\"}}}\n\n"
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    (
                        HTTPURLResponse(
                            url: testURL, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                "Content-Type": "text/event-stream",
                                HTTPHeaderName.sessionID: "sess-cancelled-init",
                            ])!,
                        Data(sseBody.utf8)
                    )
                }

                let logger = Logger(label: "mcp.test.sse.cancel") { _ in CancelOnStoredEventIDHandler() }
                let transport = HTTPClientTransport(
                    endpoint: testURL, configuration: configuration, opensStandaloneStream: false,
                    protocolVersion: Version.v2025_11_25, logger: logger)
                try await transport.connect()

                let received = Mutex<[Data]>([])
                let reader = Task {
                    for try await message in await transport.receive() {
                        received.withLock { $0.append(message) }
                    }
                }
                defer { reader.cancel() }

                let initRequest = Data(
                    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                        .utf8)
                let initSend = Task { try await transport.send(initRequest) }
                await #expect(throws: CancellationError.self) {
                    try await initSend.value
                }
                #expect(await transport.sessionID == nil)

                // Non-initialize SSE request cancelled after event ID storage must also throw
                // CancellationError (exercising processSSE's post-callback cancellation check)
                // instead of returning normally while dropping the response.
                let pingSSEBody = "id: e2\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n"
                await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                    (
                        HTTPURLResponse(
                            url: testURL, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"])!,
                        Data(pingSSEBody.utf8)
                    )
                }
                let pingRequest = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
                let pingSend = Task { try await transport.send(pingRequest) }
                await #expect(throws: CancellationError.self) {
                    try await pingSend.value
                }

                await transport.disconnect()
                _ = try? await reader.value
                #expect(received.withLock { $0 }.isEmpty)
            }

            @Test(
                "Cancellation during resumed SSE delivery throws CancellationError without yielding or committing session",
                .timeLimit(.minutes(2)))
            func cancellationDuringResumedSSEEventThrowsCancellationError() async throws {
                final class CancelOnNthStoredEventIDHandler: LogHandler, Sendable {
                    private let state: Mutex<(count: Int, target: Int, metadata: Logger.Metadata, logLevel: Logger.Level)>

                    init(target: Int) {
                        self.state = Mutex((0, target, [:], .debug))
                    }

                    func reset(target: Int) {
                        state.withLock {
                            $0.count = 0
                            $0.target = target
                        }
                    }

                    var metadata: Logger.Metadata {
                        get { state.withLock { $0.metadata } }
                        set { state.withLock { $0.metadata = newValue } }
                    }
                    var logLevel: Logger.Level {
                        get { state.withLock { $0.logLevel } }
                        set { state.withLock { $0.logLevel = newValue } }
                    }
                    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
                        get { state.withLock { $0.metadata[key] } }
                        set { state.withLock { $0.metadata[key] = newValue } }
                    }
                    func log(event: LogEvent) {
                        guard "\(event.message)" == "Stored event ID for resumability" else { return }
                        let shouldCancel = state.withLock { s -> Bool in
                            s.count += 1
                            return s.count == s.target
                        }
                        if shouldCancel {
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    }
                }

                let testURL = URL(string: "http://127.0.0.1:9/mcp")!
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]

                let logHandler = CancelOnNthStoredEventIDHandler(target: 2)
                let logger = Logger(label: "mcp.test.resumed.sse.cancel") { _ in logHandler }
                let transport = HTTPClientTransport(
                    endpoint: testURL, configuration: configuration, opensStandaloneStream: false,
                    protocolVersion: Version.v2025_11_25, logger: logger)
                try await transport.connect()

                let received = Mutex<[Data]>([])
                let reader = Task {
                    for try await message in await transport.receive() {
                        received.withLock { $0.append(message) }
                    }
                }
                defer { reader.cancel() }

                // 1. Resumed initialize SSE cancelled on the resumed GET's event must propagate
                // CancellationError out of resumeResponseStream without committing sessionID.
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    if request.httpMethod == "POST" {
                        return (
                            HTTPURLResponse(
                                url: testURL, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: [
                                    "Content-Type": "text/event-stream",
                                    HTTPHeaderName.sessionID: "sess-resumed-cancelled",
                                ])!,
                            Data("id: e1\nretry: 1\ndata: \n\n".utf8)
                        )
                    }
                    return (
                        HTTPURLResponse(
                            url: testURL, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"])!,
                        Data(
                            "id: e2\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"serverInfo\":{\"name\":\"srv\",\"version\":\"1\"}}}\n\n"
                                .utf8)
                    )
                }

                let initRequest = Data(
                    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                        .utf8)
                let initSend = Task { try await transport.send(initRequest) }
                await #expect(throws: CancellationError.self) {
                    try await initSend.value
                }
                #expect(await transport.sessionID == nil)

                // 2. Resumed non-initialize SSE cancelled on the resumed GET's event must also
                // propagate CancellationError instead of returning normally with no delivered response.
                logHandler.reset(target: 2)
                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    if request.httpMethod == "POST" {
                        return (
                            HTTPURLResponse(
                                url: testURL, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "text/event-stream"])!,
                            Data("id: p1\nretry: 1\ndata: \n\n".utf8)
                        )
                    }
                    return (
                        HTTPURLResponse(
                            url: testURL, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"])!,
                        Data("id: p2\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n".utf8)
                    )
                }

                let pingRequest = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
                let pingSend = Task { try await transport.send(pingRequest) }
                await #expect(throws: CancellationError.self) {
                    try await pingSend.value
                }

                await transport.disconnect()
                _ = try? await reader.value
                #expect(received.withLock { $0 }.isEmpty)
            }
        }
    #endif
#endif
