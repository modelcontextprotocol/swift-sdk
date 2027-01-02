import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

// MARK: - Scripted Transport for End-to-End Retry Tests

/// Transport that scripts per-send outcomes (transient errors, non-transient errors,
/// or successful responses) and records every outgoing JSON-RPC request ID and method.
actor ScriptedRetryTransport: Transport {
    enum Step: Sendable {
        case fail(any Error)
        case succeedTools([Tool])
        case succeedToolCall(String)
        case succeedEmpty
        case succeedResource(String)
        case succeedPrompt(String)
        case inputRequiredResource(String)
        case inputRequiredPrompt(String)
        case closeStream(any Error)
    }

    nonisolated let logger = Logger(label: "mcp.test.retry")

    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var isConnected = false
    private var scriptedSteps: [Step]
    private(set) var recordedRequests: [(method: String, id: ID)] = []

    init(steps: [Step]) {
        self.scriptedSteps = steps
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        self.stream = AsyncThrowingStream { continuation = $0 }
        self.continuation = continuation
    }

    func connect() async throws {
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
        continuation.finish()
    }

    func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        stream
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        guard isConnected else { throw MCPError.notConnected }
        let object = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
        guard let method = object["method"]?.stringValue, let rawID = object["id"] else {
            return
        }
        let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))

        if method == DiscoverServer.name {
            let reply = DiscoverServer.response(
                id: id,
                result: .init(
                    supportedVersions: [Version.v2026_07_28],
                    capabilities: [.resources, .tools, .prompts]
                )
            )
            continuation.yield(try JSONEncoder().encode(reply))
            return
        }

        recordedRequests.append((method: method, id: id))

        guard !scriptedSteps.isEmpty else {
            throw MCPError.internalError("No scripted step remaining for \(method)")
        }
        let step = scriptedSteps.removeFirst()
        switch step {
        case .fail(let error):
            throw error
        case .succeedTools(let tools):
            let reply = ListTools.response(id: id, result: .init(tools: tools))
            continuation.yield(try JSONEncoder().encode(reply))
        case .succeedToolCall(let text):
            let reply = CallTool.response(id: id, result: .text(text))
            continuation.yield(try JSONEncoder().encode(reply))
        case .succeedEmpty:
            let reply = Ping.response(id: id)
            continuation.yield(try JSONEncoder().encode(reply))
        case .succeedResource(let text):
            let reply = ReadResource.response(
                id: id,
                result: .init(contents: [.text(text, uri: "file:///doc.txt")])
            )
            continuation.yield(try JSONEncoder().encode(reply))
        case .succeedPrompt(let text):
            let reply = GetPrompt.response(
                id: id,
                result: .init(messages: [.user(.text(text))])
            )
            continuation.yield(try JSONEncoder().encode(reply))
        case .inputRequiredResource(let state):
            let reply = ReadResource.response(
                id: id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Allow read?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: state
                    )
                )
            )
            continuation.yield(try JSONEncoder().encode(reply))
        case .inputRequiredPrompt(let state):
            let reply = GetPrompt.response(
                id: id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Allow prompt?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: state
                    )
                )
            )
            continuation.yield(try JSONEncoder().encode(reply))
        case .closeStream(let error):
            continuation.finish(throwing: error)
        }
    }
}

/// Thread-safe counter/log helper for retry closures.
private final class AttemptRecorder: Sendable {
    private let storage = Mutex<[Int]>([])

    func record(_ value: Int) {
        storage.withLock { $0.append(value) }
    }

    var values: [Int] {
        storage.withLock { $0 }
    }
}

// MARK: - Retry Test Suite

@Suite("Client Retry Tests", .timeLimit(.minutes(2)))
struct ClientRetryTests {
    // MARK: - RetryPolicy Codable, Hashable, and Edge-Case Validation

    @Test("RetryPolicy Codable round-trip, defaults, Hashable, and clamping")
    func retryPolicyCodableAndValidation() throws {
        let policy = RetryPolicy.exponentialBackoff(
            maximumAttempts: 4,
            initialDelay: .milliseconds(150),
            maximumDelay: .seconds(8),
            multiplier: 2.5,
            usesJitter: false,
            respectsRetryAfter: false,
            retriesNonIdempotentMethods: true
        )
        let data = try JSONEncoder().encode(policy)
        let json = try JSONDecoder().decode([String: Value].self, from: data)
        #expect(json["maximumAttempts"] == .int(4))
        #expect(json["initialDelayMs"] == .int(150))
        #expect(json["maximumDelayMs"] == .int(8_000))
        #expect(json["multiplier"] == .double(2.5))
        #expect(json["usesJitter"] == .bool(false))
        #expect(json["respectsRetryAfter"] == .bool(false))
        #expect(json["retriesNonIdempotentMethods"] == .bool(true))

        let decoded = try JSONDecoder().decode(RetryPolicy.self, from: data)
        #expect(decoded == policy)
        #expect(decoded.hashValue == policy.hashValue)

        // Empty JSON decodes to .none defaults
        let sparse = try JSONDecoder().decode(RetryPolicy.self, from: Data("{}".utf8))
        #expect(sparse == .none)

        // Edge-case clamping
        let clamped = RetryPolicy(
            maximumAttempts: 0,
            initialDelay: .seconds(-2),
            maximumDelay: .seconds(-5),
            multiplier: .nan
        )
        #expect(clamped.maximumAttempts == 1)
        #expect(clamped.initialDelay == .zero)
        #expect(clamped.maximumDelay == .zero)
        #expect(clamped.multiplier == 1.0)

        let negativeAttempts = RetryPolicy(maximumAttempts: -10, multiplier: 0.25)
        #expect(negativeAttempts.maximumAttempts == 1)
        #expect(negativeAttempts.multiplier == 1.0)

        let infiniteMultiplier = RetryPolicy(maximumAttempts: 3, multiplier: .infinity)
        #expect(infiniteMultiplier.multiplier == 1.0)

        // Explicit null delay fields fall back to defaults
        let nullDelays = try JSONDecoder().decode(
            RetryPolicy.self,
            from: Data(#"{"initialDelayMs":null,"maximumDelayMs":null}"#.utf8)
        )
        #expect(nullDelays.initialDelay == .milliseconds(250))
        #expect(nullDelays.maximumDelay == .seconds(10))

        // Invalid or negative initialDelayMs / maximumDelayMs throw DecodingError
        for badJSON in [
            #"{"initialDelayMs":-1}"#,
            #"{"initialDelayMs":"fast"}"#,
            #"{"initialDelayMs":true}"#,
            #"{"initialDelayMs":{}}"#,
            #"{"maximumDelayMs":-5}"#,
            #"{"maximumDelayMs":"slow"}"#,
            #"{"maximumDelayMs":false}"#,
            #"{"maximumDelayMs":[]}"#,
        ] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(RetryPolicy.self, from: Data(badJSON.utf8))
            }
        }
    }

    // MARK: - Transient Error Classification

    @Test("isTransientError classifies transient and non-transient errors accurately")
    func transientErrorClassification() {
        // Transient errors
        #expect(RetryPolicy.isTransientError(RequestTimeoutError(method: "tools/list", timeout: .seconds(5))))
        for status in [408, 429, 502, 503, 504] {
            let http = HTTPStatusError(statusCode: status)
            #expect(RetryPolicy.isTransientError(http), "Unwrapped HTTP \(status)")
            #expect(RetryPolicy.isTransientError(MCPError.transportError(http)), "Wrapped HTTP \(status)")
        }
        for code in [
            URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost,
            .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
        ] {
            let urlError = URLError(code)
            #expect(RetryPolicy.isTransientError(urlError), "Unwrapped URLError \(code)")
            #expect(RetryPolicy.isTransientError(MCPError.transportError(urlError)), "Wrapped URLError \(code)")
        }
        for errno in [Errno.resourceTemporarilyUnavailable, .interrupted, .timedOut] {
            #expect(RetryPolicy.isTransientError(errno))
            #expect(RetryPolicy.isTransientError(MCPError.transportError(errno)))
        }
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            #expect(RetryPolicy.isTransientError(POSIXError(.EAGAIN)))
            #expect(RetryPolicy.isTransientError(POSIXError(.EINTR)))
            #expect(RetryPolicy.isTransientError(POSIXError(.ETIMEDOUT)))
            #expect(RetryPolicy.isTransientError(MCPError.transportError(POSIXError(.ETIMEDOUT))))
            #expect(!RetryPolicy.isTransientError(POSIXError(.EACCES)))
        #endif

        // Non-transient errors (must never be classified as transient)
        #expect(!RetryPolicy.isTransientError(CancellationError()))
        #expect(!RetryPolicy.isTransientError(MCPError.transportError(CancellationError())))
        #expect(!RetryPolicy.isTransientError(MCPError.parseError("bad json")))
        #expect(!RetryPolicy.isTransientError(MCPError.invalidRequest("bad")))
        #expect(!RetryPolicy.isTransientError(MCPError.methodNotFound("nope")))
        #expect(!RetryPolicy.isTransientError(MCPError.invalidParams("bad")))
        #expect(!RetryPolicy.isTransientError(MCPError.internalError("boom")))
        #expect(!RetryPolicy.isTransientError(MCPError.serverError(code: -32050, message: "custom")))
        #expect(!RetryPolicy.isTransientError(MCPError.resourceNotFound(uri: "file:///a")))
        #expect(!RetryPolicy.isTransientError(MCPError.headerMismatch("mismatch")))
        #expect(!RetryPolicy.isTransientError(MCPError.notConnected))
        #expect(!RetryPolicy.isTransientError(MCPError.alreadyConnected))
        #expect(!RetryPolicy.isTransientError(MCPError.requestFinished))
        #expect(!RetryPolicy.isTransientError(MCPError.connectionClosed))

        let decodingErr = ResultDecodingError(
            expectedTypeName: "Foo",
            rawResult: .null,
            underlyingError: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))
        )
        #expect(!RetryPolicy.isTransientError(decodingErr))
        #expect(!RetryPolicy.isTransientError(OAuthAuthorizationError.tokenRequestFailed))
        #expect(!RetryPolicy.isTransientError(MCPError.transportError(OAuthAuthorizationError.tokenRequestFailed)))

        for status in [400, 401, 403, 404, 405, 422, 500, 501] {
            let http = HTTPStatusError(statusCode: status)
            #expect(!RetryPolicy.isTransientError(http), "HTTP \(status) must not be transient")
            #expect(!RetryPolicy.isTransientError(MCPError.transportError(http)))
        }
        #expect(!RetryPolicy.isTransientError(URLError(.badURL)))
        #expect(!RetryPolicy.isTransientError(URLError(.cancelled)))
        #expect(!RetryPolicy.isTransientError(Errno.permissionDenied))

        // CustomNSError and plain NSError in NSURLErrorDomain (e.g. from custom transports).
        struct BridgedURLError: CustomNSError {
            static var errorDomain: String { NSURLErrorDomain }
            let errorCode: Int
        }
        struct OtherDomainError: CustomNSError {
            static var errorDomain: String { "com.example.other" }
            let errorCode: Int
        }
        for code in [
            URLError.timedOut.rawValue,
            URLError.cannotFindHost.rawValue,
            URLError.cannotConnectToHost.rawValue,
            URLError.networkConnectionLost.rawValue,
            URLError.dnsLookupFailed.rawValue,
            URLError.notConnectedToInternet.rawValue,
        ] {
            let bridged = BridgedURLError(errorCode: code)
            #expect(RetryPolicy.isTransientError(bridged), "Bridged NSURLError \(code)")
            #expect(RetryPolicy.isTransientError(MCPError.transportError(bridged)), "Wrapped bridged NSURLError \(code)")

            let nsError = NSError(domain: NSURLErrorDomain, code: code)
            #expect(RetryPolicy.isTransientError(nsError), "NSError NSURLErrorDomain \(code)")
            #expect(RetryPolicy.isTransientError(MCPError.transportError(nsError)), "Wrapped NSError NSURLErrorDomain \(code)")
        }
        #expect(!RetryPolicy.isTransientError(BridgedURLError(errorCode: URLError.badURL.rawValue)))
        #expect(!RetryPolicy.isTransientError(BridgedURLError(errorCode: URLError.cancelled.rawValue)))
        #expect(!RetryPolicy.isTransientError(OtherDomainError(errorCode: URLError.timedOut.rawValue)))
        #expect(!RetryPolicy.isTransientError(NSError(domain: NSURLErrorDomain, code: URLError.badURL.rawValue)))
        #expect(!RetryPolicy.isTransientError(NSError(domain: NSURLErrorDomain, code: URLError.cancelled.rawValue)))
        #expect(!RetryPolicy.isTransientError(NSError(domain: "com.example.other", code: URLError.timedOut.rawValue)))
    }

    // MARK: - RFC 9110 Retry-After Parsing & Backoff Math

    @Test("RFC 9110 Retry-After parses delay-seconds and IMF-fixdate accurately")
    func retryAfterParsing() {
        // Known RFC 9110 §5.6.7 example: Sun, 06 Nov 1994 08:49:37 GMT == Unix epoch 784_111_777
        let epoch1994 = Date(timeIntervalSince1970: 784_111_777)

        // delay-seconds
        #expect(RetryPolicy.parseRetryAfter("0", now: epoch1994) == .zero)
        #expect(RetryPolicy.parseRetryAfter("5", now: epoch1994) == .seconds(5))
        #expect(RetryPolicy.parseRetryAfter("  42\t", now: epoch1994) == .seconds(42))
        #expect(
            RetryPolicy.parseRetryAfter("999999999999999999999999999999", now: epoch1994)
                == AsyncSleeper.maxSleepDuration
        )

        // Exact IMF-fixdate match -> 0s
        #expect(RetryPolicy.parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", now: epoch1994) == .zero)
        // 15 seconds in the future
        let fifteenEarlier = Date(timeIntervalSince1970: 784_111_777 - 15)
        #expect(RetryPolicy.parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", now: fifteenEarlier) == .seconds(15))
        // Past date clamps to .zero
        let tenLater = Date(timeIntervalSince1970: 784_111_777 + 10)
        #expect(RetryPolicy.parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", now: tenLater) == .zero)

        // Leap year 2024-02-29 00:00:00 UTC == 1_709_164_800
        let beforeLeap = Date(timeIntervalSince1970: 1_709_164_800 - 30)
        #expect(RetryPolicy.parseRetryAfter("Thu, 29 Feb 2024 00:00:00 GMT", now: beforeLeap) == .seconds(30))

        // Non-leap year Feb 29 rejected
        #expect(RetryPolicy.parseRetryAfter("Wed, 29 Feb 2023 00:00:00 GMT", now: beforeLeap) == nil)
        // Invalid calendar day April 31 rejected
        #expect(RetryPolicy.parseRetryAfter("Wed, 31 Apr 2026 00:00:00 GMT", now: beforeLeap) == nil)

        // Malformed values return nil
        for invalid in [
            "",
            "   ",
            "-5",
            "+5",
            "1.5",
            "5s",
            "not-a-date",
            "Sun, 06 Nov 1994 08:49:37 UTC",
            "Foo, 06 Nov 1994 08:49:37 GMT",
            "Sun, 06 Foo 1994 08:49:37 GMT",
            "Sun, 06 Nov 1994 24:00:00 GMT",
            "Sun, 06 Nov 1994 08:60:00 GMT",
        ] {
            #expect(RetryPolicy.parseRetryAfter(invalid, now: epoch1994) == nil, "Should reject: \(invalid)")
        }
    }

    @Test("Backoff computes exponential delays, jitter, Retry-After capping, and overflow safety")
    func backoffCalculation() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let timeoutErr = RequestTimeoutError(method: "ping", timeout: .seconds(1))

        // Deterministic exponential backoff without jitter
        let noJitter = RetryPolicy.exponentialBackoff(
            maximumAttempts: 5,
            initialDelay: .milliseconds(200),
            maximumDelay: .milliseconds(700),
            multiplier: 2.0,
            usesJitter: false
        )
        #expect(noJitter.delay(forFailedAttempt: 1, error: timeoutErr, now: now) == .milliseconds(200))
        #expect(noJitter.delay(forFailedAttempt: 2, error: timeoutErr, now: now) == .milliseconds(400))
        #expect(noJitter.delay(forFailedAttempt: 3, error: timeoutErr, now: now) == .milliseconds(700))
        #expect(noJitter.delay(forFailedAttempt: 4, error: timeoutErr, now: now) == .milliseconds(700))

        // Full jitter scales computed delay by randomUnit in [0, 1]
        let withJitter = RetryPolicy.exponentialBackoff(
            maximumAttempts: 4,
            initialDelay: .milliseconds(400),
            maximumDelay: .seconds(10),
            multiplier: 2.0,
            usesJitter: true
        )
        #expect(withJitter.delay(forFailedAttempt: 1, error: timeoutErr, now: now, randomUnit: { 0.0 }) == .zero)
        #expect(withJitter.delay(forFailedAttempt: 1, error: timeoutErr, now: now, randomUnit: { 0.5 }) == .milliseconds(200))
        #expect(withJitter.delay(forFailedAttempt: 1, error: timeoutErr, now: now, randomUnit: { 1.0 }) == .milliseconds(400))

        // Retry-After overrides backoff and caps at maximumDelay
        let rateLimited = MCPError.transportError(HTTPStatusError(statusCode: 429, headers: ["retry-after": "3"]))
        #expect(withJitter.delay(forFailedAttempt: 1, error: rateLimited, now: now, randomUnit: { 0.0 }) == .seconds(3))

        let hugeRetryAfter = MCPError.transportError(HTTPStatusError(statusCode: 429, headers: ["Retry-After": "999"]))
        #expect(withJitter.delay(forFailedAttempt: 1, error: hugeRetryAfter, now: now) == .seconds(10))

        // respectsRetryAfter == false falls back to exponential backoff
        let ignoreHeader = RetryPolicy.exponentialBackoff(
            initialDelay: .milliseconds(250),
            maximumDelay: .seconds(10),
            usesJitter: false,
            respectsRetryAfter: false
        )
        #expect(ignoreHeader.delay(forFailedAttempt: 1, error: rateLimited, now: now) == .milliseconds(250))

        // Extreme multiplier / attempt count / zero initialDelay never overflows or produces NaN
        let extreme = RetryPolicy(
            maximumAttempts: 500,
            initialDelay: .seconds(1),
            maximumDelay: .seconds(30),
            multiplier: 1e100,
            usesJitter: false
        )
        #expect(extreme.delay(forFailedAttempt: 200, error: timeoutErr, now: now) == .seconds(30))

        let zeroInitial = RetryPolicy(
            maximumAttempts: 5,
            initialDelay: .zero,
            maximumDelay: .seconds(10),
            multiplier: 1e100,
            usesJitter: false
        )
        #expect(zeroInitial.delay(forFailedAttempt: 200, error: timeoutErr, now: now) == .zero)
    }

    // MARK: - Client.withRetry

    @Test("Client.withRetry retries transient errors with Retry-After and stops on success")
    func withRetryTransientAndRetryAfter() async throws {
        // Wall clock set 2s before Sun, 06 Nov 1994 08:49:37 GMT (epoch 784_111_777)
        let clock = TestClock(
            wallDate: Date(timeIntervalSince1970: 784_111_775),
            autoAdvance: true,
            randomValues: [1.0]
        )
        let policy = RetryPolicy.exponentialBackoff(
            maximumAttempts: 4,
            initialDelay: .milliseconds(100),
            maximumDelay: .seconds(5),
            usesJitter: false,
            respectsRetryAfter: true
        )
        let counter = AttemptCounter()
        let result = try await Client.withRetry(policy: policy, sleeper: clock.sleeper) {
            switch counter.next() {
            case 1:
                // Delay-seconds Retry-After: 1s
                throw MCPError.transportError(HTTPStatusError(statusCode: 429, headers: ["Retry-After": "1"]))
            case 2:
                // IMF-fixdate Retry-After: clock advanced by 1s to 784_111_776 -> 1s remaining!
                throw MCPError.transportError(
                    HTTPStatusError(statusCode: 503, headers: ["Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT"])
                )
            default:
                return "recovered"
            }
        }

        #expect(result == "recovered")
        #expect(clock.recordedSleeps == [.seconds(1), .seconds(1)])
    }

    @Test("Client.withRetry never retries CancellationError even with custom shouldRetry")
    func withRetryNeverRetriesCancellationError() async throws {
        let clock = TestClock(autoAdvance: true)
        let attempts = AttemptRecorder()
        let policy = RetryPolicy.exponentialBackoff(maximumAttempts: 5, usesJitter: false)

        await #expect(throws: CancellationError.self) {
            _ = try await Client.withRetry(
                policy: policy,
                sleeper: clock.sleeper,
                shouldRetry: { _, _ in true }
            ) {
                attempts.record(1)
                throw CancellationError()
            }
        }
        #expect(attempts.values.count == 1)
        #expect(clock.recordedSleeps.isEmpty)
    }

    @Test("Parent cancellation during backoff sleep exits withRetry immediately with CancellationError")
    func withRetryParentCancellationDuringBackoff() async throws {
        let clock = TestClock(autoAdvance: false)
        let attempts = AttemptRecorder()
        let policy = RetryPolicy.exponentialBackoff(
            maximumAttempts: 5,
            initialDelay: .seconds(10),
            usesJitter: false
        )

        let task = Task {
            try await Client.withRetry(policy: policy, sleeper: clock.sleeper) {
                attempts.record(1)
                throw RequestTimeoutError(method: "tools/list", timeout: .seconds(1))
            }
        }

        try await clock.waitForWaiters(atLeast: 1)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(attempts.values.count == 1)
    }

    @Test("Client.withRetry passes 1-based failed attempt number to shouldRetry and throws last error when exhausted")
    func withRetryCustomPredicateAndExhaustion() async throws {
        let clock = TestClock(autoAdvance: true)
        let seenAttempts = AttemptRecorder()
        let policy = RetryPolicy.exponentialBackoff(
            maximumAttempts: 3,
            initialDelay: .milliseconds(50),
            usesJitter: false
        )

        struct CustomError: Error, Equatable { let index: Int }
        let counter = AttemptCounter()

        do {
            _ = try await Client.withRetry(
                policy: policy,
                sleeper: clock.sleeper,
                shouldRetry: { _, attempt in
                    seenAttempts.record(attempt)
                    return true
                }
            ) {
                throw CustomError(index: counter.next())
            }
            Issue.record("Expected CustomError")
        } catch let error as CustomError {
            #expect(error == CustomError(index: 3))
        }

        #expect(seenAttempts.values == [1, 2])
        #expect(clock.recordedSleeps == [.milliseconds(50), .milliseconds(100)])
    }

    // MARK: - End-to-End Client.perform Retry & Idempotency Gating

    @Test("Client retries idempotent methods with fresh JSON-RPC IDs on transient failures")
    func clientRetriesIdempotentMethodWithFreshIDs() async throws {
        let clock = TestClock(autoAdvance: true)
        let transport = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 429, headers: ["Retry-After": "1"]))),
            .succeedTools([Tool(name: "ping_tool", description: "ok", inputSchema: ["type": "object"])]),
        ])
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(100), usesJitter: false)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        _ = try await client.connect(transport: transport)

        let result = try await client.listTools()
        #expect(result.tools.map(\.name) == ["ping_tool"])

        let recorded = await transport.recordedRequests
        #expect(recorded.count == 3)
        #expect(recorded.allSatisfy { $0.method == ListTools.name })
        // Every retry must carry a distinct JSON-RPC ID
        let uniqueIDs = Set(recorded.map(\.id))
        #expect(uniqueIDs.count == 3)
        #expect(clock.recordedSleeps == [.milliseconds(100), .seconds(1)])

        await client.disconnect()
    }

    @Test("Client skips auto-retry on tools/call unless retriesNonIdempotentMethods is true")
    func clientRespectsMethodIdempotencyGating() async throws {
        // Default: retriesNonIdempotentMethods == false -> tools/call is NOT retried
        let clock1 = TestClock(autoAdvance: true)
        let transport1 = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
            .succeedToolCall("should not reach"),
        ])
        let client1 = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 3, usesJitter: false)),
            ]
        )
        await client1.setSleeper(clock1.sleeper)
        _ = try await client1.connect(transport: transport1)

        await #expect(throws: MCPError.self) {
            _ = try await client1.callTool(name: "charge_card")
        }
        #expect(await transport1.recordedRequests.count == 1)
        #expect(clock1.recordedSleeps.isEmpty)
        await client1.disconnect()

        // Opt-in: retriesNonIdempotentMethods == true -> tools/call IS retried with fresh IDs
        let clock2 = TestClock(autoAdvance: true)
        let transport2 = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
            .succeedToolCall("charged"),
        ])
        let client2 = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(
                    .exponentialBackoff(
                        maximumAttempts: 3,
                        initialDelay: .milliseconds(50),
                        usesJitter: false,
                        retriesNonIdempotentMethods: true
                    )
                ),
            ]
        )
        await client2.setSleeper(clock2.sleeper)
        _ = try await client2.connect(transport: transport2)

        let callResult = try await client2.callTool(name: "charge_card")
        #expect(callResult.content == [.text("charged")])
        let recorded2 = await transport2.recordedRequests
        #expect(recorded2.count == 2)
        #expect(Set(recorded2.map(\.id)).count == 2)
        await client2.disconnect()

        // Explicit Client.withRetry retries tools/call even when client.configuration.retryPolicy == .none
        let clock3 = TestClock(autoAdvance: true)
        let transport3 = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 502))),
            .succeedToolCall("explicit-retry"),
        ])
        let client3 = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        _ = try await client3.connect(transport: transport3)

        let explicitResult = try await Client.withRetry(
            policy: .exponentialBackoff(maximumAttempts: 2, initialDelay: .milliseconds(50), usesJitter: false),
            sleeper: clock3.sleeper
        ) {
            try await client3.callTool(name: "safe_tool")
        }
        #expect(explicitResult.content == [.text("explicit-retry")])
        #expect(await transport3.recordedRequests.count == 2)
        await client3.disconnect()
    }

    @Test("Client does not auto-retry non-transient errors on idempotent methods")
    func clientDoesNotRetryNonTransientErrors() async throws {
        let nonTransientErrors: [any Error] = [
            MCPError.invalidParams("bad cursor"),
            MCPError.transportError(HTTPStatusError(statusCode: 400)),
            MCPError.transportError(HTTPStatusError(statusCode: 404)),
            MCPError.transportError(OAuthAuthorizationError.tokenRequestFailed),
            ResultDecodingError(
                expectedTypeName: "ListTools.Result",
                rawResult: .null,
                underlyingError: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))
            ),
        ]

        for error in nonTransientErrors {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(error),
                .succeedTools([]),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            await #expect(throws: (any Error).self) {
                _ = try await client.listTools()
            }
            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }
    }

    @Test("Client retries timed-out idempotent request with a fresh JSON-RPC ID")
    func clientRetriesAfterRequestTimeout() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .requestTimeout(.seconds(2)),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 2, initialDelay: .seconds(1), usesJitter: false)),
            ]
        )
        await client.setSleeper(clock.sleeper)

        // Connect stateless
        let connectTask = Task { try await client.connect(transport: transport) }
        #expect(await eventually { await transport.sentData.count >= 1 })
        let discoverRawID = try #require(await transport.sentMessages().first?["id"])
        let discoverID = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(discoverRawID))
        try await transport.enqueueResponse(
            DiscoverServer.response(
                id: discoverID,
                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init(tools: .init()))
            )
        )
        _ = try await connectTask.value

        let listTask = Task { try await client.listTools() }

        // Attempt 1 sent; wait for its 2s timeout to park, then expire it
        #expect(await eventually { await transport.sentData.count == 2 })
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(2))

        // Backoff sleep (1s) parks; advance to trigger attempt 2
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(1))

        // Attempt 2 sent with a fresh JSON-RPC ID
        #expect(await eventually { await transport.sentData.count == 3 })
        let messages = await transport.sentMessages()
        let firstID = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(try #require(messages[1]["id"])))
        let secondID = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(try #require(messages[2]["id"])))
        #expect(firstID != secondID)

        try await transport.enqueueResponse(
            ListTools.response(
                id: secondID,
                result: .init(tools: [Tool(name: "after_retry", description: "ok", inputSchema: ["type": "object"])])
            )
        )

        let result = try await listTask.value
        #expect(result.tools.map(\.name) == ["after_retry"])
        #expect(await transport.abandonedRequestIDs == [firstID])
        await client.disconnect()
    }

    // MARK: - Scoped Regression Tests

    @Test("RetryPolicy clamps invalid values when mutated and preserves Equatable/Hashable for NaN")
    func retryPolicyMutationClamping() {
        var policy = RetryPolicy.exponentialBackoff(
            maximumAttempts: 3,
            initialDelay: .milliseconds(250),
            maximumDelay: .seconds(10),
            multiplier: 2.0
        )

        policy.maximumAttempts = 0
        #expect(policy.maximumAttempts == 1)
        policy.maximumAttempts = -4
        #expect(policy.maximumAttempts == 1)

        policy.initialDelay = .seconds(-2)
        #expect(policy.initialDelay == .zero)

        policy.maximumDelay = .milliseconds(-50)
        #expect(policy.maximumDelay == .zero)

        policy.multiplier = 0.5
        #expect(policy.multiplier == 1.0)
        policy.multiplier = .infinity
        #expect(policy.multiplier == 1.0)
        policy.multiplier = -.infinity
        #expect(policy.multiplier == 1.0)
        policy.multiplier = .nan
        #expect(policy.multiplier == 1.0)
        #expect(policy == policy)
        #expect(Set([policy]).contains(policy))
    }

    @Test("RFC 9110 Retry-After handles century leap years, leap seconds, capping, and malformed fallback")
    func retryAfterBoundaryCases() {
        // Century non-leap year 1900-02-29 must be rejected
        let ref1900 = Date(timeIntervalSince1970: -2_203_977_600)
        #expect(RetryPolicy.parseRetryAfter("Thu, 29 Feb 1900 00:00:00 GMT", now: ref1900) == nil)

        // Quadricentennial leap year 2000-02-29 00:00:00 GMT == Unix epoch 951_782_400
        let before2000Leap = Date(timeIntervalSince1970: 951_782_400 - 25)
        #expect(
            RetryPolicy.parseRetryAfter("Tue, 29 Feb 2000 00:00:00 GMT", now: before2000Leap) == .seconds(25)
        )

        // Leap second 1998-12-31 23:59:60 GMT == Unix epoch 915_148_800
        let beforeLeapSecond = Date(timeIntervalSince1970: 915_148_800 - 10)
        #expect(
            RetryPolicy.parseRetryAfter("Thu, 31 Dec 1998 23:59:60 GMT", now: beforeLeapSecond) == .seconds(10)
        )

        // IMF-fixdate far in the future is capped by maximumDelay
        let policy = RetryPolicy.exponentialBackoff(
            maximumAttempts: 3,
            initialDelay: .milliseconds(250),
            maximumDelay: .seconds(5),
            usesJitter: false,
            respectsRetryAfter: true
        )
        let farFutureDateError = MCPError.transportError(
            HTTPStatusError(statusCode: 429, headers: ["Retry-After": "Tue, 29 Feb 2000 00:00:00 GMT"])
        )
        #expect(
            policy.delay(forFailedAttempt: 1, error: farFutureDateError, now: before2000Leap) == .seconds(5)
        )

        // Malformed Retry-After falls back to exponential backoff
        let malformedHeaderError = MCPError.transportError(
            HTTPStatusError(statusCode: 429, headers: ["Retry-After": "not-a-valid-header"])
        )
        #expect(
            policy.delay(forFailedAttempt: 1, error: malformedHeaderError, now: before2000Leap)
                == .milliseconds(250)
        )
        #expect(
            policy.delay(forFailedAttempt: 2, error: malformedHeaderError, now: before2000Leap)
                == .milliseconds(500)
        )
    }

    @Test("RFC 9110 §5.6.7 Retry-After parses rfc850-date and asctime-date formats")
    func retryAfterObsDateFormats() {
        // Known RFC 9110 §5.6.7 timestamp: 1994-11-06 08:49:37 GMT == Unix epoch 784_111_777
        let epoch1994 = Date(timeIntervalSince1970: 784_111_777)
        let fifteenEarlier1994 = Date(timeIntervalSince1970: 784_111_777 - 15)
        let tenLater1994 = Date(timeIntervalSince1970: 784_111_777 + 10)

        // 1. rfc850-date: "Sunday, 06-Nov-94 08:49:37 GMT"
        #expect(RetryPolicy.parseRetryAfter("Sunday, 06-Nov-94 08:49:37 GMT", now: epoch1994) == .zero)
        #expect(RetryPolicy.parseRetryAfter("Sunday, 06-Nov-94 08:49:37 GMT", now: fifteenEarlier1994) == .seconds(15))
        #expect(RetryPolicy.parseRetryAfter("Sunday, 06-Nov-94 08:49:37 GMT", now: tenLater1994) == .zero)

        // All long weekday names accepted
        for dayName in ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"] {
            #expect(
                RetryPolicy.parseRetryAfter("\(dayName), 06-Nov-94 08:49:37 GMT", now: fifteenEarlier1994)
                    == .seconds(15)
            )
        }

        // RFC 9110 §5.6.7 50-year 2-digit year window relative to 2026-01-01 00:00:00 GMT (1_767_225_600)
        let jan2026 = Date(timeIntervalSince1970: 1_767_225_600)
        // '76' -> 2076 (+50 years, NOT > 50) -> stays 2076 (in the future)
        let year76Delay = RetryPolicy.parseRetryAfter("Saturday, 01-Jan-76 00:00:00 GMT", now: jan2026)
        #expect(year76Delay != nil && year76Delay! > .zero)
        // '77' -> 2077 (+51 years, > 50) -> shifted back 100 years to 1977 (in the past -> .zero)
        #expect(RetryPolicy.parseRetryAfter("Saturday, 01-Jan-77 00:00:00 GMT", now: jan2026) == .zero)
        // '94' in 2026 -> 1994 (past -> .zero)
        #expect(RetryPolicy.parseRetryAfter("Sunday, 06-Nov-94 08:49:37 GMT", now: jan2026) == .zero)
        // Century wrap-around: '05' relative to 1994 -> 2005 (+11 years, in the future)
        let year05Delay = RetryPolicy.parseRetryAfter("Saturday, 01-Jan-05 00:00:00 GMT", now: epoch1994)
        #expect(year05Delay != nil && year05Delay! > .zero)

        // Leap year validation after 2-digit year resolution: 2000-02-29 is valid, 2001-02-29 is invalid
        let before2000Leap = Date(timeIntervalSince1970: 951_782_400 - 20)
        #expect(RetryPolicy.parseRetryAfter("Tuesday, 29-Feb-00 00:00:00 GMT", now: before2000Leap) == .seconds(20))
        #expect(RetryPolicy.parseRetryAfter("Thursday, 29-Feb-01 00:00:00 GMT", now: before2000Leap) == nil)

        // 2. asctime-date: single-digit space-padded day (" 6") and two-digit day ("16" / "06")
        #expect(RetryPolicy.parseRetryAfter("Sun Nov  6 08:49:37 1994", now: epoch1994) == .zero)
        #expect(RetryPolicy.parseRetryAfter("Sun Nov  6 08:49:37 1994", now: fifteenEarlier1994) == .seconds(15))
        #expect(RetryPolicy.parseRetryAfter("Sun Nov  6 08:49:37 1994", now: tenLater1994) == .zero)
        #expect(RetryPolicy.parseRetryAfter("Sun Nov 06 08:49:37 1994", now: fifteenEarlier1994) == .seconds(15))

        // Two-digit day: 1994-11-16 08:49:37 GMT == 784_111_777 + 10 * 86_400 = 784_975_777
        let beforeNov16 = Date(timeIntervalSince1970: 784_975_777 - 45)
        #expect(RetryPolicy.parseRetryAfter("Wed Nov 16 08:49:37 1994", now: beforeNov16) == .seconds(45))

        // Leap year validation in asctime-date
        let before2024Leap = Date(timeIntervalSince1970: 1_709_164_800 - 12)
        #expect(RetryPolicy.parseRetryAfter("Thu Feb 29 00:00:00 2024", now: before2024Leap) == .seconds(12))
        #expect(RetryPolicy.parseRetryAfter("Wed Feb 29 00:00:00 2023", now: before2024Leap) == nil)

        // 3. Invalid rfc850-date and asctime-date values rejected
        for invalid in [
            "Sun, 06-Nov-94 08:49:37 GMT",           // short weekday in rfc850-date
            "Funday, 06-Nov-94 08:49:37 GMT",        // invalid weekday
            "Sunday, 06 Nov 94 08:49:37 GMT",        // spaces instead of hyphens
            "Sunday, 06-Nov-94 08:49:37 UTC",        // non-GMT timezone
            "Sunday, 31-Apr-94 08:49:37 GMT",        // invalid calendar date
            "Sunday, 06-Nov-1994 08:49:37 GMT",      // 4-digit year in rfc850-date
            "Sun Nov 6 08:49:37 1994",               // missing space pad in asctime-date
            "Sun Nov  0 08:49:37 1994",              // day 0
            "Sun Nov 31 08:49:37 1994",              // invalid calendar date
            "Sunday Nov  6 08:49:37 1994",           // long weekday in asctime-date
            "Sun Foo  6 08:49:37 1994",              // invalid month
            "Sun Nov  6 24:00:00 1994",              // invalid hour
        ] {
            #expect(RetryPolicy.parseRetryAfter(invalid, now: epoch1994) == nil, "Should reject: \(invalid)")
        }
    }

    // MARK: - MRTR Round 2+ Retry Gating (readResource / getPrompt)

    @Test("readResource and getPrompt auto-retry Round 1 failures, but gate Round 2+ failures after elicitation")
    func mrtrRound2RetryGatingForReadResourceAndGetPrompt() async throws {
        // 1. Round 1 failures on readResource and getPrompt remain auto-retried with fresh IDs
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("round1-recovered"),
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 502))),
                .succeedPrompt("prompt-round1-recovered"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let res = try await client.readResource(uri: "file:///doc.txt")
            #expect(res.contents.first?.body == .text("round1-recovered"))

            let prompt = try await client.getPrompt(name: "greet")
            #expect(prompt.messages.first?.content == .text("prompt-round1-recovered"))

            let recorded = await transport.recordedRequests
            #expect(recorded.count == 4)
            #expect(Set(recorded.map(\.id)).count == 4)
            await client.disconnect()
        }

        // 2. Round 2 failure after elicitation on readResource does NOT auto-retry by default
        do {
            let clock = TestClock(autoAdvance: true)
            let elicitationCount = AttemptCounter()
            let transport = ScriptedRetryTransport(steps: [
                .inputRequiredResource("state-r1"),
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("should-not-reach"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                capabilities: [.elicitation],
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            await client.setElicitationHandler { _, _ in
                _ = elicitationCount.next()
                return .accept(["ok": .bool(true)])
            }
            _ = try await client.connect(transport: transport)

            await #expect(throws: MCPError.self) {
                _ = try await client.readResource(uri: "file:///doc.txt")
            }
            // Exactly 2 requests sent (Round 1 + Round 2), zero outer retries, elicitation ran once
            #expect(await transport.recordedRequests.count == 2)
            #expect(elicitationCount.next() == 2)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // 3. Round 2 failure after elicitation on getPrompt does NOT auto-retry by default
        do {
            let clock = TestClock(autoAdvance: true)
            let elicitationCount = AttemptCounter()
            let transport = ScriptedRetryTransport(steps: [
                .inputRequiredPrompt("state-p1"),
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedPrompt("should-not-reach"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                capabilities: [.elicitation],
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            await client.setElicitationHandler { _, _ in
                _ = elicitationCount.next()
                return .accept(["ok": .bool(true)])
            }
            _ = try await client.connect(transport: transport)

            await #expect(throws: MCPError.self) {
                _ = try await client.getPrompt(name: "greet")
            }
            #expect(await transport.recordedRequests.count == 2)
            #expect(elicitationCount.next() == 2)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // 4. Round 2 failure after elicitation DOES auto-retry when retriesNonIdempotentMethods == true
        do {
            let clock = TestClock(autoAdvance: true)
            let elicitationCount = AttemptCounter()
            let transport = ScriptedRetryTransport(steps: [
                // Attempt 1: Round 1 asks input -> Round 2 fails 503
                .inputRequiredResource("state-r1"),
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                // Attempt 2: Round 1 asks input -> Round 2 succeeds
                .inputRequiredResource("state-r2"),
                .succeedResource("retried-after-round2"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                capabilities: [.elicitation],
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(
                        .exponentialBackoff(
                            maximumAttempts: 3,
                            initialDelay: .milliseconds(50),
                            usesJitter: false,
                            retriesNonIdempotentMethods: true
                        )
                    ),
                ]
            )
            await client.setSleeper(clock.sleeper)
            await client.setElicitationHandler { _, _ in
                _ = elicitationCount.next()
                return .accept(["ok": .bool(true)])
            }
            _ = try await client.connect(transport: transport)

            let res = try await client.readResource(uri: "file:///doc.txt")
            #expect(res.contents.first?.body == .text("retried-after-round2"))
            #expect(await transport.recordedRequests.count == 4)
            #expect(elicitationCount.next() == 3)
            #expect(clock.recordedSleeps == [.milliseconds(50)])
            await client.disconnect()
        }

        // 5. Round 2 RequestTimeoutError after elicitation on readResource does NOT auto-retry by default
        do {
            let clock = TestClock()
            let transport = TimeoutTestTransport(abandonReturnsTrue: true)
            let client = Client(
                name: "test",
                version: "1.0",
                capabilities: [.elicitation],
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .requestTimeout(.seconds(3)),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(1), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }

            let connectTask = Task { try await client.connect(transport: transport) }
            #expect(await eventually { await transport.sentData.count >= 1 })
            let discoverRawID = try #require(await transport.sentMessages().first?["id"])
            let discoverID = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(discoverRawID))
            try await transport.enqueueResponse(
                DiscoverServer.response(
                    id: discoverID,
                    result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.resources])
                )
            )
            _ = try await connectTask.value

            let readTask = Task { try await client.readResource(uri: "file:///doc.txt") }
            #expect(await eventually { await transport.sentData.count == 2 })
            try await clock.waitForWaiters(atLeast: 1)

            // Round 1 returns input_required -> elicitation runs -> Round 2 sent
            let round1ID = try JSONDecoder().decode(
                ID.self, from: JSONEncoder().encode(try #require(await transport.sentMessages()[1]["id"]))
            )
            try await transport.enqueueResponse(
                ReadResource.response(
                    id: round1ID,
                    result: .inputRequired(
                        .requests(
                            [
                                "confirm": .elicitation(
                                    message: "Allow?",
                                    requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                                )
                            ],
                            requestState: "timeout-r1"
                        )
                    )
                )
            )
            #expect(await eventually { await transport.sentData.count == 3 })

            // Round 2 times out at 3s -> MUST NOT auto-retry!
            clock.advance(by: .seconds(3))
            do {
                _ = try await readTask.value
                Issue.record("Expected RequestTimeoutError without auto-retry on Round 2")
            } catch let error as RequestTimeoutError {
                #expect(error.method == ReadResource.name)
                #expect(error.timeout == .seconds(3))
            }
            #expect(await transport.sentData.count == 3)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }
    }

    @Test("connectionDidClose during Round 2 of readResource does not sleep or retry")
    func connectionDidCloseDuringRound2DoesNotRetry() async throws {
        let clock = TestClock(autoAdvance: true)
        let elicitationCount = AttemptCounter()
        let transport = ScriptedRetryTransport(steps: [
            .inputRequiredResource("state-close-r1"),
            .closeStream(URLError(.networkConnectionLost)),
        ])
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(1), usesJitter: false)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        await client.setElicitationHandler { _, _ in
            _ = elicitationCount.next()
            return .accept(["ok": .bool(true)])
        }
        _ = try await client.connect(transport: transport)

        do {
            _ = try await client.readResource(uri: "file:///doc.txt")
            Issue.record("Expected transportError(URLError.networkConnectionLost) without retry")
        } catch let error as MCPError {
            if case .transportError(let underlying) = error,
                let urlError = underlying as? URLError
            {
                #expect(urlError.code == .networkConnectionLost)
            } else {
                Issue.record("Expected MCPError.transportError(URLError(.networkConnectionLost)), got \(error)")
            }
        }

        // Exactly 2 requests sent (Round 1 + Round 2), zero retries, zero backoff sleeps, elicitation ran once.
        #expect(await transport.recordedRequests.count == 2)
        #expect(elicitationCount.next() == 2)
        #expect(clock.recordedSleeps.isEmpty)
        await client.disconnect()
    }

    // MARK: - Connection Lifecycle, Manual MRTR, and HTTPClientTransport Retries

    @Test("connectionDidClose with transient error on standard method or Round 1 does not sleep or mask error")
    func connectionDidCloseOnStandardMethodAndRound1PreservesErrorWithoutRetry() async throws {
        // 1. Standard idempotent method (tools/list)
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .closeStream(URLError(.networkConnectionLost))
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(1), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            do {
                _ = try await client.listTools()
                Issue.record("Expected transportError(URLError.networkConnectionLost)")
            } catch let error as MCPError {
                if case .transportError(let underlying) = error,
                    let urlError = underlying as? URLError
                {
                    #expect(urlError.code == .networkConnectionLost)
                } else {
                    Issue.record("Expected MCPError.transportError(URLError(.networkConnectionLost)), got \(error)")
                }
            }

            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // 2. Round 1 of an MRTR carrier (resources/read)
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .closeStream(URLError(.networkConnectionLost))
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(1), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            do {
                _ = try await client.readResource(uri: "file:///round1.txt")
                Issue.record("Expected transportError(URLError.networkConnectionLost)")
            } catch let error as MCPError {
                if case .transportError(let underlying) = error,
                    let urlError = underlying as? URLError
                {
                    #expect(urlError.code == .networkConnectionLost)
                } else {
                    Issue.record("Expected MCPError.transportError(URLError(.networkConnectionLost)), got \(error)")
                }
            }

            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }
    }

    @Test("disconnect() during Client.perform backoff sleep interrupts immediately with connectionClosed")
    func disconnectDuringBackoffSleepInterruptsRetry() async throws {
        let clock = TestClock(autoAdvance: false)
        let transport = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
            .succeedTools([Tool(name: "should-not-run", description: "", inputSchema: .object([:]))]),
        ])
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(60), usesJitter: false)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        _ = try await client.connect(transport: transport)

        let callTask = Task { try await client.listTools() }
        try await clock.waitForWaiters(atLeast: 1)

        await client.disconnect()

        do {
            _ = try await callTask.value
            Issue.record("Expected MCPError.connectionClosed when disconnect() interrupts backoff")
        } catch let error as MCPError {
            #expect(error == .connectionClosed)
        }

        #expect(await transport.recordedRequests.count == 1)
    }

    @Test("Reconnect during Client.perform backoff sleep interrupts old retry and never sends on new transport")
    func reconnectDuringBackoffSleepNeverSendsOnNewTransport() async throws {
        let clock = TestClock(autoAdvance: false)
        let firstTransport = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
            .succeedTools([Tool(name: "stale", description: "", inputSchema: .object([:]))]),
        ])
        let secondTransport = ScriptedRetryTransport(steps: [
            .succeedTools([Tool(name: "fresh", description: "", inputSchema: .object([:]))])
        ])
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(60), usesJitter: false)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        _ = try await client.connect(transport: firstTransport)

        let callTask = Task { try await client.listTools() }
        try await clock.waitForWaiters(atLeast: 1)

        // Reconnect while the old request is sleeping in backoff
        _ = try await client.connect(transport: secondTransport)

        do {
            _ = try await callTask.value
            Issue.record("Expected MCPError.connectionClosed when reconnect supersedes backoff")
        } catch let error as MCPError {
            #expect(error == .connectionClosed)
        }

        #expect(await firstTransport.recordedRequests.count == 1)
        #expect(await secondTransport.recordedRequests.isEmpty)
        await client.disconnect()
    }

    @Test("Parent task cancellation during Client.perform backoff sleep throws CancellationError immediately")
    func parentCancellationDuringBackoffSleepExitsWithCancellationError() async throws {
        let clock = TestClock(autoAdvance: false)
        let transport = ScriptedRetryTransport(steps: [
            .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
            .succeedTools([Tool(name: "never", description: "", inputSchema: .object([:]))]),
        ])
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .seconds(60), usesJitter: false)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        _ = try await client.connect(transport: transport)

        let callTask = Task { try await client.listTools() }
        try await clock.waitForWaiters(atLeast: 1)

        callTask.cancel()

        do {
            _ = try await callTask.value
            Issue.record("Expected CancellationError when task is cancelled during backoff")
        } catch is CancellationError {
            // Expected
        }

        #expect(await transport.recordedRequests.count == 1)
        await client.disconnect()
    }

    @Test("Manual Round 2+ MRTR ReadResource, GetPrompt, and AnyMethod requests do not auto-retry unless opted in")
    func manualRound2MRTRRequestsRespectRetriesNonIdempotentMethods() async throws {
        // ReadResource with requestState and retriesNonIdempotentMethods: false -> no retry
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("should-not-retry"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let manualRead = ReadResource.request(.init(uri: "file:///doc.txt", requestState: "round-2-state"))
            do {
                _ = try await client.perform(manualRead)
                Issue.record("Expected HTTP 503 without retry for manual Round 2+ ReadResource")
            } catch let error as MCPError {
                #expect(RetryPolicy.httpStatusError(from: error)?.statusCode == 503)
            }
            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // GetPrompt with inputResponses and retriesNonIdempotentMethods: false -> no retry
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedPrompt("should-not-retry"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let inputResponse = InputResponse.elicitation(.accept(["ok": .bool(true)]))
            let manualPrompt = GetPrompt.request(
                .init(name: "wizard", inputResponses: ["confirm": inputResponse])
            )
            do {
                _ = try await client.perform(manualPrompt)
                Issue.record("Expected HTTP 503 without retry for manual Round 2+ GetPrompt")
            } catch let error as MCPError {
                #expect(RetryPolicy.httpStatusError(from: error)?.statusCode == 503)
            }
            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // Dynamic AnyMethod request with requestState in Value object -> no retry
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("should-not-retry"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let anyRequest = Request<AnyMethod>(
                method: ReadResource.name,
                params: .object(["uri": .string("file:///doc.txt"), "requestState": .string("opaque")])
            )
            do {
                _ = try await client.perform(anyRequest)
                Issue.record("Expected HTTP 503 without retry for manual Round 2+ AnyMethod")
            } catch let error as MCPError {
                #expect(RetryPolicy.httpStatusError(from: error)?.statusCode == 503)
            }
            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // Custom Method targeting resources/read carrying requestState (not conforming to internal InputRespondingParameters) -> no retry
        do {
            enum CustomReadResource: MCP.Method {
                static let name = ReadResource.name
                struct Parameters: Hashable, Codable, Sendable {
                    let uri: String
                    let requestState: String?
                }
                typealias Result = ReadResource.Result
            }

            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("should-not-retry"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let customRequest = CustomReadResource.request(.init(uri: "file:///doc.txt", requestState: "custom-r2"))
            do {
                _ = try await client.perform(customRequest)
                Issue.record("Expected HTTP 503 without retry for custom Round 2+ Method")
            } catch let error as MCPError {
                #expect(RetryPolicy.httpStatusError(from: error)?.statusCode == 503)
            }
            #expect(await transport.recordedRequests.count == 1)
            #expect(clock.recordedSleeps.isEmpty)
            await client.disconnect()
        }

        // Round 1 custom Method targeting resources/read with requestState: nil -> still auto-retried
        do {
            enum CustomReadResource: MCP.Method {
                static let name = ReadResource.name
                struct Parameters: Hashable, Codable, Sendable {
                    let uri: String
                    let requestState: String?
                }
                typealias Result = ReadResource.Result
            }

            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("custom-r1-retried"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let customRound1 = CustomReadResource.request(.init(uri: "file:///doc.txt", requestState: nil))
            let result = try await client.perform(customRound1)
            #expect(result.contents.first?.body == .text("custom-r1-retried"))
            #expect(await transport.recordedRequests.count == 2)
            #expect(clock.recordedSleeps == [.milliseconds(50)])
            await client.disconnect()
        }

        // Fail-closed: custom Method on an MRTR carrier whose Parameters fail to encode is treated as carrying state
        do {
            enum UnencodableReadResource: MCP.Method {
                static let name = ReadResource.name
                struct Parameters: Hashable, Codable, Sendable {
                    struct EncodeFailure: Error {}
                    func encode(to encoder: Encoder) throws { throw EncodeFailure() }
                }
                typealias Result = ReadResource.Result
            }
            #expect(Client.carriesInputRoundState(for: UnencodableReadResource.request(.init())) == true)
        }

        // Dynamic AnyMethod request with explicit null requestState -> treated as Round 1 and still retried
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("null-state-retried"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(.exponentialBackoff(maximumAttempts: 3, initialDelay: .milliseconds(50), usesJitter: false)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let anyNullRequest = Request<AnyMethod>(
                method: ReadResource.name,
                params: .object(["uri": .string("file:///doc.txt"), "requestState": .null])
            )
            _ = try await client.perform(anyNullRequest)
            #expect(await transport.recordedRequests.count == 2)
            #expect(clock.recordedSleeps == [.milliseconds(50)])
            await client.disconnect()
        }

        // With retriesNonIdempotentMethods: true -> manual Round 2+ ReadResource IS retried
        do {
            let clock = TestClock(autoAdvance: true)
            let transport = ScriptedRetryTransport(steps: [
                .fail(MCPError.transportError(HTTPStatusError(statusCode: 503))),
                .succeedResource("retried-ok"),
            ])
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .multiRoundTrip(.disabled),
                    .retryPolicy(
                        .exponentialBackoff(
                            maximumAttempts: 3,
                            initialDelay: .milliseconds(50),
                            usesJitter: false,
                            retriesNonIdempotentMethods: true
                        )
                    ),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let manualRead = ReadResource.request(.init(uri: "file:///doc.txt", requestState: "round-2-state"))
            let result = try await client.perform(manualRead)
            #expect(result.contents.first?.body == .text("retried-ok"))
            #expect(await transport.recordedRequests.count == 2)
            #expect(clock.recordedSleeps == [.milliseconds(50)])
            await client.disconnect()
        }
    }

    #if swift(>=6.1) && HTTPClient
        @Test("Client over HTTPClientTransport retries HTTP 429 (Retry-After) and HTTP 503 with fresh IDs")
        func httpClientTransportRetries429WithRetryAfterAnd503() async throws {
            let clock = TestClock(autoAdvance: true)
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let listToolIDs = Mutex<[ID]>([])

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = readHTTPRequestBody(request)
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let method = json["method"] as? String ?? ""
                let id = try decodeJSONRPCID(from: json)

                if method == DiscoverServer.name {
                    let reply = try JSONEncoder().encode(
                        DiscoverServer.response(
                            id: id,
                            result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.tools])
                        )
                    )
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (response, reply)
                }

                let attempt = listToolIDs.withLock { ids -> Int in
                    ids.append(id)
                    return ids.count
                }
                if attempt == 1 {
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 429,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Retry-After": "3"]
                    )!
                    return (response, Data())
                }
                if attempt == 2 {
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 503,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (response, Data())
                }

                let reply = try JSONEncoder().encode(
                    ListTools.response(
                        id: id,
                        result: .init(tools: [Tool(name: "http-ok", description: "", inputSchema: .object([:]))])
                    )
                )
                let response = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, reply)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false
            )
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .retryPolicy(
                        .exponentialBackoff(
                            maximumAttempts: 3,
                            initialDelay: .milliseconds(250),
                            maximumDelay: .seconds(10),
                            multiplier: 2.0,
                            usesJitter: false,
                            respectsRetryAfter: true
                        )
                    ),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let result = try await client.listTools()
            #expect(result.tools.map(\.name) == ["http-ok"])

            let seenIDs = listToolIDs.withLock { $0 }
            #expect(seenIDs.count == 3)
            #expect(Set(seenIDs).count == 3)
            // Attempt 1 -> 429 Retry-After: 3 -> sleeps 3s; Attempt 2 -> 503 -> exponential backoff 250ms * 2 = 500ms.
            #expect(clock.recordedSleeps == [.seconds(3), .milliseconds(500)])

            await client.disconnect()
        }
    #endif
}
