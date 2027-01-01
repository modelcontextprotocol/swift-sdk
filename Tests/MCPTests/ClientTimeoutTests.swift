import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Deterministic Virtual Clock & Bounded Wait Helpers

/// Thrown when a bounded test synchronization helper times out before its condition is met.
struct TestWaitTimeoutError: Error, CustomStringConvertible {
    let description: String
}

/// Bounded one-shot signal for deterministic test synchronization.
final class TestSignal: Sendable {
    private struct State {
        var signaled = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state = Mutex(State())

    func signal() {
        let pending = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            guard !state.signaled else { return [] }
            state.signaled = true
            let waiters = state.waiters.map(\.continuation)
            state.waiters.removeAll()
            return waiters
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait(
        timeout: Duration = .seconds(30),
        description: String = "signal",
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout, clock: .continuous)
            } catch {
                return
            }
            let expired = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            if let expired {
                let message = "Timed out after \(timeout) waiting for \(description)"
                Issue.record("\(message)", sourceLocation: sourceLocation)
                expired.resume(throwing: TestWaitTimeoutError(description: message))
            }
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action {
                    case resumeNow
                    case cancelNow
                    case park
                }
                let action = state.withLock { state -> Action in
                    if state.signaled {
                        return .resumeNow
                    }
                    if Task.isCancelled {
                        return .cancelNow
                    }
                    state.waiters.append((id: waiterID, continuation: continuation))
                    return .park
                }
                switch action {
                case .resumeNow:
                    continuation.resume()
                case .cancelNow:
                    continuation.resume(throwing: CancellationError())
                case .park:
                    break
                }
            }
        } onCancel: {
            let cancelled = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}

/// Deterministic virtual clock/sleeper for timeout and retry tests.
///
/// Advances only when the test calls ``advance(by:)`` (or immediately when
/// `autoAdvance` is enabled), eliminating wall-clock flakiness.
final class TestClock: Sendable {
    private struct Waiter {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct WaiterHook {
        let id: UUID
        let threshold: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    /// What ``sleepUntil(_:)`` does after looking at the state. A type of `TestClock`
    /// rather than local to the closure: the Windows compiler fails to build the
    /// debug info of the local enum.
    private enum SleepAction {
        case resumeNow
        case cancelNow
        case park([CheckedContinuation<Void, any Error>])
    }

    private struct State {
        var current: ContinuousClock.Instant
        var wallDate: Date
        var autoAdvance: Bool
        var waiters: [Waiter] = []
        var waiterHooks: [WaiterHook] = []
        var recordedSleeps: [Duration] = []
        var randomValues: [Double]
        var randomIndex: Int = 0
    }

    private let state: Mutex<State>

    init(
        start: ContinuousClock.Instant = .now,
        wallDate: Date = Date(timeIntervalSince1970: 1_700_000_000),
        autoAdvance: Bool = false,
        randomValues: [Double] = [1.0]
    ) {
        self.state = Mutex(
            State(
                current: start,
                wallDate: wallDate,
                autoAdvance: autoAdvance,
                randomValues: randomValues
            )
        )
    }

    var now: ContinuousClock.Instant {
        state.withLock { $0.current }
    }

    var wallDate: Date {
        state.withLock { $0.wallDate }
    }

    var recordedSleeps: [Duration] {
        state.withLock { $0.recordedSleeps }
    }

    var waiterCount: Int {
        state.withLock { $0.waiters.count }
    }

    func advance(by duration: Duration) {
        let (sec, atto) = duration.components
        let seconds = Double(sec) + Double(atto) / 1e18
        let ready: [CheckedContinuation<Void, any Error>] = state.withLock { state in
            state.current += duration
            state.wallDate = state.wallDate.addingTimeInterval(seconds)
            var toResume: [CheckedContinuation<Void, any Error>] = []
            var remaining: [Waiter] = []
            for waiter in state.waiters {
                if waiter.deadline <= state.current {
                    toResume.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            state.waiters = remaining
            return toResume
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    func waitForWaiters(
        atLeast count: Int = 1,
        timeout: Duration = .seconds(30),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try Task.checkCancellation()
        let hookID = UUID()
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout, clock: .continuous)
            } catch {
                return
            }
            let expired = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.waiterHooks.firstIndex(where: { $0.id == hookID }) else { return nil }
                return state.waiterHooks.remove(at: index).continuation
            }
            if let expired {
                let message = "Timed out after \(timeout) waiting for at least \(count) TestClock waiter(s)"
                Issue.record("\(message)", sourceLocation: sourceLocation)
                expired.resume(throwing: TestWaitTimeoutError(description: message))
            }
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action {
                    case resumeNow
                    case cancelNow
                    case park
                }
                let action = state.withLock { state -> Action in
                    if state.waiters.count >= count {
                        return .resumeNow
                    }
                    if Task.isCancelled {
                        return .cancelNow
                    }
                    state.waiterHooks.append(WaiterHook(id: hookID, threshold: count, continuation: continuation))
                    return .park
                }
                switch action {
                case .resumeNow:
                    continuation.resume()
                case .cancelNow:
                    continuation.resume(throwing: CancellationError())
                case .park:
                    break
                }
            }
        } onCancel: {
            let cancelled = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.waiterHooks.firstIndex(where: { $0.id == hookID }) else { return nil }
                return state.waiterHooks.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func sleepUntil(_ deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let action: SleepAction = state.withLock { state in
                    if Task.isCancelled {
                        return .cancelNow
                    }
                    if deadline <= state.current {
                        return .resumeNow
                    }
                    if state.autoAdvance {
                        let delta = state.current.duration(to: deadline)
                        let (sec, atto) = delta.components
                        state.current = deadline
                        state.wallDate = state.wallDate.addingTimeInterval(Double(sec) + Double(atto) / 1e18)
                        return .resumeNow
                    }
                    state.waiters.append(Waiter(id: waiterID, deadline: deadline, continuation: continuation))
                    var satisfiedHooks: [CheckedContinuation<Void, any Error>] = []
                    var remainingHooks: [WaiterHook] = []
                    for hook in state.waiterHooks {
                        if state.waiters.count >= hook.threshold {
                            satisfiedHooks.append(hook.continuation)
                        } else {
                            remainingHooks.append(hook)
                        }
                    }
                    state.waiterHooks = remainingHooks
                    return .park(satisfiedHooks)
                }
                switch action {
                case .resumeNow:
                    continuation.resume()
                case .cancelNow:
                    continuation.resume(throwing: CancellationError())
                case .park(let hooks):
                    for hook in hooks { hook.resume() }
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = self.state.withLock { state in
                guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func sleepFor(_ duration: Duration) async throws {
        try Task.checkCancellation()
        let target: ContinuousClock.Instant = state.withLock { state in
            state.recordedSleeps.append(duration)
            return state.current + duration
        }
        try await sleepUntil(target)
    }

    var sleeper: AsyncSleeper {
        AsyncSleeper(
            now: { [self] in self.now },
            sleepUntil: { [self] deadline in try await self.sleepUntil(deadline) },
            sleepFor: { [self] duration in try await self.sleepFor(duration) },
            wallClock: { [self] in self.wallDate },
            randomUnit: { [self] in
                self.state.withLock { state in
                    guard !state.randomValues.isEmpty else { return 1.0 }
                    let value = state.randomValues[state.randomIndex % state.randomValues.count]
                    state.randomIndex += 1
                    return value
                }
            }
        )
    }
}

// MARK: - Test Transports

/// Transport that simulates stateless HTTP `abandonRequest` and/or interactive OAuth
/// authorization time reported via `authorizationEnd(of:)`.
actor TimeoutTestTransport: Transport {
    nonisolated let logger = Logger(label: "mcp.test.timeout")

    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private(set) var isConnected = false
    private(set) var didDisconnect = false
    private(set) var sentData: [Data] = []
    private(set) var abandonedRequestIDs: [ID] = []
    private let abandonReturnsTrue: Bool
    private let hangConnect: Bool

    /// When non-nil, `authorizationEnd(of:)` suspends until resumed via ``finishAuthorization(at:)``.
    private var authInProgress = false
    private var authEndedAt: ContinuousClock.Instant?
    private var perIDAuthEnabled = false
    private var authEndedByID: [ID: ContinuousClock.Instant] = [:]
    private var authWaiters: [CheckedContinuation<Void, Never>] = []
    private let authCheckedSignal = TestSignal()
    private(set) var authorizationEndCalls = 0
    private var connectContinuation: CheckedContinuation<Void, any Error>?

    private var blockDidNegotiate = false
    private var didNegotiateGate: CheckedContinuation<Void, Never>?
    private let didNegotiateEnteredSignal = TestSignal()

    private var blockAbandon = false
    private var abandonGate: CheckedContinuation<Void, Never>?
    private let abandonEnteredSignal = TestSignal()

    init(
        abandonReturnsTrue: Bool = false,
        hangConnect: Bool = false,
        blockDidNegotiate: Bool = false,
        blockAbandon: Bool = false
    ) {
        self.abandonReturnsTrue = abandonReturnsTrue
        self.hangConnect = hangConnect
        self.blockDidNegotiate = blockDidNegotiate
        self.blockAbandon = blockAbandon
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        self.stream = AsyncThrowingStream { continuation = $0 }
        self.continuation = continuation
    }

    func connect() async throws {
        if hangConnect {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled || didDisconnect {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    connectContinuation = cont
                }
            } onCancel: {
                Task { await self.cancelPendingConnect() }
            }
        }
        isConnected = true
    }

    private func cancelPendingConnect() {
        connectContinuation?.resume(throwing: CancellationError())
        connectContinuation = nil
    }

    func disconnect() async {
        didDisconnect = true
        isConnected = false
        connectContinuation?.resume(throwing: MCPError.connectionClosed)
        connectContinuation = nil
        didNegotiateGate?.resume()
        didNegotiateGate = nil
        abandonGate?.resume()
        abandonGate = nil
        for waiter in authWaiters { waiter.resume() }
        authWaiters.removeAll()
        continuation.finish()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        guard isConnected else { throw MCPError.notConnected }
        sentData.append(data)
    }

    func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        stream
    }

    func didNegotiate(protocolVersion version: String) async {
        didNegotiateEnteredSignal.signal()
        if blockDidNegotiate {
            await withCheckedContinuation { didNegotiateGate = $0 }
        }
    }

    func waitForDidNegotiateEntered(
        timeout: Duration = .seconds(30),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await didNegotiateEnteredSignal.wait(
            timeout: timeout, description: "didNegotiate", sourceLocation: sourceLocation
        )
    }

    func releaseDidNegotiate() {
        blockDidNegotiate = false
        didNegotiateGate?.resume()
        didNegotiateGate = nil
    }

    @discardableResult
    func abandonRequest(_ id: ID) async -> Bool {
        abandonedRequestIDs.append(id)
        abandonEnteredSignal.signal()
        if blockAbandon {
            await withCheckedContinuation { abandonGate = $0 }
        }
        return abandonReturnsTrue
    }

    func waitForAbandonEntered(
        timeout: Duration = .seconds(30),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await abandonEnteredSignal.wait(
            timeout: timeout, description: "abandonRequest", sourceLocation: sourceLocation
        )
    }

    func releaseAbandon() {
        blockAbandon = false
        abandonGate?.resume()
        abandonGate = nil
    }

    func enablePerIDAuthorization() {
        perIDAuthEnabled = true
    }

    func setAuthorizationEnd(_ instant: ContinuousClock.Instant?, for id: ID) {
        perIDAuthEnabled = true
        authEndedByID[id] = instant
    }

    func beginAuthorization() {
        authInProgress = true
        authEndedAt = nil
    }

    func finishAuthorization(at instant: ContinuousClock.Instant) {
        authInProgress = false
        authEndedAt = instant
        let waiters = authWaiters
        authWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitForAuthorizationCheck(
        timeout: Duration = .seconds(30),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await authCheckedSignal.wait(
            timeout: timeout, description: "authorizationEnd", sourceLocation: sourceLocation
        )
    }

    func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? {
        authorizationEndCalls += 1
        authCheckedSignal.signal()

        if authInProgress {
            await withCheckedContinuation { authWaiters.append($0) }
        }
        if perIDAuthEnabled {
            return authEndedByID[id]
        }
        return authEndedAt
    }

    func enqueue(_ data: Data) {
        continuation.yield(data)
    }

    func enqueueResponse<M: MCP.Method>(_ response: Response<M>) throws {
        enqueue(try JSONEncoder().encode(response))
    }

    func enqueueNotification<N: MCP.Notification>(_ notification: Message<N>) throws {
        enqueue(try JSONEncoder().encode(notification))
    }

    func sentMessages() -> [[String: Value]] {
        sentData.compactMap { (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue }
    }
}

/// Connects a `Client` over `TimeoutTestTransport` at `2026-07-28` (stateless).
private func connectStateless(_ client: Client, over transport: TimeoutTestTransport) async throws {
    let connectTask = Task { try await client.connect(transport: transport) }
    #expect(await eventually { await transport.sentData.count >= 1 })
    let sent = await transport.sentMessages()
    let discoverID = try #require(
        sent.first(where: { $0["method"]?.stringValue == DiscoverServer.name })?["id"]
    )
    let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(discoverID))
    try await transport.enqueueResponse(
        DiscoverServer.response(
            id: id,
            result: .init(
                supportedVersions: [Version.v2026_07_28],
                capabilities: [.resources, .tools]
            )
        )
    )
    _ = try await connectTask.value
}

// MARK: - Timeout Test Suite

@Suite("Client Timeout Tests", .timeLimit(.minutes(2)))
struct ClientTimeoutTests {
    // MARK: - RequestTimeout & Configuration Coding

    @Test("RequestTimeout Codable round-trip, clamping, and validation")
    func requestTimeoutCodableAndValidation() throws {
        let timeout = RequestTimeout(.seconds(30), resetsOnProgress: true, maximumTotalDuration: .seconds(120))
        let data = try JSONEncoder().encode(timeout)
        let json = try JSONDecoder().decode([String: Value].self, from: data)
        #expect(json["durationMs"] == .int(30_000))
        #expect(json["resetsOnProgress"] == .bool(true))
        #expect(json["maximumTotalDurationMs"] == .int(120_000))
        #expect(try JSONDecoder().decode(RequestTimeout.self, from: data) == timeout)

        // Default values omit maximumTotalDurationMs and default resetsOnProgress to false
        let minimal = RequestTimeout(.milliseconds(500))
        let minimalData = try JSONEncoder().encode(minimal)
        let minimalJSON = try JSONDecoder().decode([String: Value].self, from: minimalData)
        #expect(minimalJSON["durationMs"] == .int(500))
        #expect(minimalJSON["resetsOnProgress"] == .bool(false))
        #expect(minimalJSON["maximumTotalDurationMs"] == nil)
        #expect(try JSONDecoder().decode(RequestTimeout.self, from: minimalData) == minimal)

        // Decoding JSON without optional resetsOnProgress defaults to false
        let decodedSparse = try JSONDecoder().decode(
            RequestTimeout.self, from: Data(#"{"durationMs":2500}"#.utf8)
        )
        #expect(decodedSparse == RequestTimeout(.milliseconds(2500), resetsOnProgress: false))

        // Negative durations clamp to .zero
        let negative = RequestTimeout(.seconds(-5), maximumTotalDuration: .seconds(-1))
        #expect(negative.duration == .zero)
        #expect(negative.maximumTotalDuration == .zero)
        let negativeRoundTrip = try JSONDecoder().decode(RequestTimeout.self, from: JSONEncoder().encode(negative))
        #expect(negativeRoundTrip == negative)

        // Missing or invalid durationMs fails decoding
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(RequestTimeout.self, from: Data("{}".utf8))
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(RequestTimeout.self, from: Data(#"{"durationMs":-1}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(RequestTimeout.self, from: Data(#"{"durationMs":"fast"}"#.utf8))
        }

        // Explicit null maximumTotalDurationMs decodes as nil
        let explicitNullMax = try JSONDecoder().decode(
            RequestTimeout.self,
            from: Data(#"{"durationMs":1000,"maximumTotalDurationMs":null}"#.utf8)
        )
        #expect(explicitNullMax.maximumTotalDuration == nil)

        // Malformed or negative maximumTotalDurationMs throws DecodingError
        for badJSON in [
            #"{"durationMs":1000,"maximumTotalDurationMs":-1}"#,
            #"{"durationMs":1000,"maximumTotalDurationMs":"slow"}"#,
            #"{"durationMs":1000,"maximumTotalDurationMs":true}"#,
            #"{"durationMs":1000,"maximumTotalDurationMs":{}}"#,
        ] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(RequestTimeout.self, from: Data(badJSON.utf8))
            }
        }
    }

    @Test("Client.Configuration timeout and retry Codable round-trip and backwards compatibility")
    func clientConfigurationCoding() throws {
        // Backwards decoding of legacy JSON without new keys
        let legacy = try JSONDecoder().decode(
            Client.Configuration.self, from: Data(#"{"strict":true}"#.utf8)
        )
        #expect(legacy.isStrict == true)
        #expect(legacy.connectTimeout == nil)
        #expect(legacy.requestTimeout == nil)
        #expect(legacy.retryPolicy == .none)

        // Full round-trip with all new fields populated
        let config: Client.Configuration = [
            .connectTimeout(.seconds(15)),
            .requestTimeout(.seconds(30), resetsOnProgress: true, maximumTotalDuration: .seconds(90)),
            .retryPolicy(.exponentialBackoff(maximumAttempts: 4, initialDelay: .milliseconds(100), usesJitter: false)),
        ]
        let expected = Client.Configuration(
            connectTimeout: .seconds(15),
            requestTimeout: RequestTimeout(.seconds(30), resetsOnProgress: true, maximumTotalDuration: .seconds(90)),
            retryPolicy: .exponentialBackoff(maximumAttempts: 4, initialDelay: .milliseconds(100), usesJitter: false)
        )
        #expect(config == expected)

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(Client.Configuration.self, from: data)
        #expect(decoded == config)

        let raw = try JSONDecoder().decode([String: Value].self, from: data)
        #expect(raw["connectTimeoutMs"] == .int(15_000))
        #expect(raw["requestTimeout"]?.objectValue?["durationMs"] == .int(30_000))
        #expect(raw["retryPolicy"]?.objectValue?["maximumAttempts"] == .int(4))

        // Option overload accepting RequestTimeout? including nil reset
        let resetConfig: Client.Configuration = [
            .requestTimeout(RequestTimeout(.seconds(5))),
            .requestTimeout(nil),
            .connectTimeout(.seconds(5)),
            .connectTimeout(nil),
        ]
        #expect(resetConfig.requestTimeout == nil)
        #expect(resetConfig.connectTimeout == nil)
    }

    @Test("RequestTimeoutError descriptions include method, optional ID, and timeout")
    func requestTimeoutErrorDescriptions() {
        let withID = RequestTimeoutError(method: "tools/call", requestID: .number(7), timeout: .seconds(5))
        #expect(withID.errorDescription?.contains("tools/call") == true)
        #expect(withID.errorDescription?.contains("7") == true)

        let withoutID = RequestTimeoutError(method: "connect", timeout: .seconds(10))
        #expect(withoutID.requestID == nil)
        #expect(withoutID.errorDescription?.contains("connect") == true)
    }

    // MARK: - connectTimeout

    @Test("connectTimeout disconnects unresponsive server and throws RequestTimeoutError(method: connect)")
    func connectTimeoutDisconnectsUnresponsiveServer() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.seconds(5))]
        )
        await client.setSleeper(clock.sleeper)

        let connectTask = Task { try await client.connect(transport: transport) }
        // Wait for initialize to be sent and the connect watchdog timer to park
        #expect(await eventually { await transport.sentData.count == 1 })
        try await clock.waitForWaiters(atLeast: 1)

        clock.advance(by: .seconds(5))

        do {
            _ = try await connectTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == "connect")
            #expect(error.requestID == nil)
            #expect(error.timeout == .seconds(5))
        }

        #expect(await client.isConnected == false)
        #expect(await transport.didDisconnect == true)
        // Per MCP spec, initialize must not be cancelled on the wire
        let methods = await transport.sentMessages().compactMap { $0["method"]?.stringValue }
        #expect(methods == [Initialize.name])
    }

    @Test("connectTimeout handles hung transport.connect() and disconnects cleanly")
    func connectTimeoutHungTransportConnect() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(hangConnect: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.seconds(3))]
        )
        await client.setSleeper(clock.sleeper)

        let connectTask = Task { try await client.connect(transport: transport) }
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(3))

        do {
            _ = try await connectTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == "connect")
            #expect(error.timeout == .seconds(3))
        }

        #expect(await client.isConnected == false)
        #expect(await transport.didDisconnect == true)
    }

    @Test("connectTimeout excludes transport OAuth sign-in time via authorizationEnd(of:)")
    func connectTimeoutExcludesOAuthSignIn() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport()
        await transport.beginAuthorization()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28), .connectTimeout(.seconds(5))]
        )
        await client.setSleeper(clock.sleeper)

        let connectTask = Task { try await client.connect(transport: transport) }
        #expect(await eventually { await transport.sentData.count == 1 })
        try await clock.waitForWaiters(atLeast: 1)

        // Advance past connectTimeout while OAuth sign-in is still in progress
        clock.advance(by: .seconds(5))
        try await transport.waitForAuthorizationCheck()

        // Sign-in takes another 60 seconds and finishes
        clock.advance(by: .seconds(60))
        await transport.finishAuthorization(at: clock.now)

        // Timer should now re-arm for a fresh 5s window after auth end
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(2))

        // Server responds within the post-auth window -> connect succeeds!
        let sent = await transport.sentMessages()
        let rawID = try #require(sent.first?["id"])
        let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))
        try await transport.enqueueResponse(
            DiscoverServer.response(
                id: id,
                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
            )
        )

        let info = try await connectTask.value
        #expect(info.protocolVersion == Version.v2026_07_28)
        await client.disconnect()
    }

    // MARK: - requestTimeout (2025-11-25 & 2026-07-28)

    @Test("requestTimeout sends notifications/cancelled at 2025-11-25 and throws RequestTimeoutError")
    func requestTimeoutHandshakeSendsCancelledNotification() async throws {
        let clock = TestClock()
        let transport = MockTransport()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .requestTimeout(.seconds(4))]
        )
        await client.setSleeper(clock.sleeper)
        try await connectAnsweringInitialize(client, over: transport)

        let listTask = Task { try await client.listTools() }
        // initialize + initialized + tools/list
        try await transport.waitForSentMessages(count: 3)
        try await clock.waitForWaiters(atLeast: 1)

        clock.advance(by: .seconds(4))

        var timedOutID: ID?
        do {
            _ = try await listTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListTools.name)
            #expect(error.timeout == .seconds(4))
            timedOutID = error.requestID
        }
        let expectedID = try #require(timedOutID)

        // Client must send notifications/cancelled naming the timed-out request ID
        #expect(
            await eventually {
                let messages = await transport.sentData.compactMap {
                    (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue
                }
                return messages.contains { message in
                    guard message["method"]?.stringValue == CancelledNotification.name,
                        let params = message["params"]?.objectValue,
                        let reason = params["reason"]?.stringValue
                    else { return false }
                    let encodedID = try? JSONDecoder().decode(
                        ID.self, from: JSONEncoder().encode(params["requestId"] ?? .null)
                    )
                    return encodedID == expectedID && reason == "Request timed out"
                }
            }
        )

        await client.disconnect()
    }

    @Test("requestTimeout calls abandonRequest without notifications/cancelled at 2026-07-28 HTTP")
    func requestTimeoutStatelessAbandonsRequest() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(3))]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        let listTask = Task { try await client.listTools() }
        #expect(await eventually { await transport.sentData.count == 2 })
        try await clock.waitForWaiters(atLeast: 1)

        clock.advance(by: .seconds(3))

        var timedOutID: ID?
        do {
            _ = try await listTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListTools.name)
            #expect(error.timeout == .seconds(3))
            timedOutID = error.requestID
        }
        let expectedID = try #require(timedOutID)

        #expect(await eventually { await transport.abandonedRequestIDs == [expectedID] })
        let methods = await transport.sentMessages().compactMap { $0["method"]?.stringValue }
        #expect(!methods.contains(CancelledNotification.name))

        await client.disconnect()
    }

    // MARK: - Progress Reset & maximumTotalDuration

    @Test("resetsOnProgress extends deadline without consuming handle.progress and enforces maximumTotalDuration")
    func resetsOnProgressAndEnforcesMaximumTotalDuration() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        let token = ProgressToken.string("progress-1")
        let handle = try await client.startToolCall(
            name: "index",
            meta: Metadata(progressToken: token)
        )
        #expect(await eventually { await transport.sentData.count == 2 })

        // Concurrently iterate handle.progress to verify progress tracking does NOT consume it
        let progressCollector = Task<[Double], Never> {
            var values: [Double] = []
            for await update in handle.progress {
                values.append(update.progress)
            }
            return values
        }

        let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(12))
        let resultTask = Task { try await handle.value(timeout: timeout) }
        try await clock.waitForWaiters(atLeast: 1)

        // t+3s: progress #1 arrives (extends inactivity deadline to t+8s)
        clock.advance(by: .seconds(3))
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 1, total: 10))
        )
        #expect(await eventually { await client.lastProgress(for: handle.id) != nil })

        // t+5s: initial deadline wakes, sees progress at t+3s, re-arms for t+8s
        clock.advance(by: .seconds(2))
        try await clock.waitForWaiters(atLeast: 1)

        // t+7s: progress #2 arrives (extends inactivity deadline to t+12s, hitting maximumTotalDuration)
        clock.advance(by: .seconds(2))
        let secondProgressTime = clock.now
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 2, total: 10))
        )
        #expect(await eventually { await client.lastProgress(for: handle.id) == secondProgressTime })

        // t+8s: timer wakes, re-arms for t+12s
        clock.advance(by: .seconds(1))
        try await clock.waitForWaiters(atLeast: 1)

        // t+11s: progress #3 arrives, but maximumTotalDuration (t+12s) still caps it
        clock.advance(by: .seconds(3))
        let thirdProgressTime = clock.now
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 3, total: 10))
        )
        #expect(await eventually { await client.lastProgress(for: handle.id) == thirdProgressTime })

        // t+12s: hard cap fires!
        clock.advance(by: .seconds(1))

        do {
            _ = try await resultTask.value
            Issue.record("Expected RequestTimeoutError at maximumTotalDuration")
        } catch let error as RequestTimeoutError {
            #expect(error.method == CallTool.name)
            #expect(error.requestID == handle.id)
            #expect(error.timeout == .seconds(12))
        }

        // Caller's handle.progress stream received every single update and finished cleanly
        let receivedProgress = await progressCollector.value
        #expect(receivedProgress == [1, 2, 3])

        await client.disconnect()
    }

    @Test("resetsOnProgress succeeds when response arrives after progress extends deadline")
    func resetsOnProgressSucceedsAfterExtension() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        let token = ProgressToken.string("progress-ok")
        let handle = try await client.startToolCall(
            name: "build",
            meta: Metadata(progressToken: token)
        )
        #expect(await eventually { await transport.sentData.count == 2 })

        let resultTask = Task {
            try await handle.value(timeout: RequestTimeout(.seconds(5), resetsOnProgress: true))
        }
        try await clock.waitForWaiters(atLeast: 1)

        // Progress at t+4s extends deadline to t+9s
        clock.advance(by: .seconds(4))
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 50, total: 100))
        )
        #expect(await eventually { await client.lastProgress(for: handle.id) != nil })

        // Advance past original 5s deadline to t+5s -> timer re-arms for t+9s
        clock.advance(by: .seconds(1))
        try await clock.waitForWaiters(atLeast: 1)

        // Response arrives at t+7s (past original 5s, within extended 9s)
        clock.advance(by: .seconds(2))
        try await transport.enqueueResponse(
            CallTool.response(id: handle.id, result: .text("built"))
        )

        let result = try await resultTask.value
        #expect(result.content == [.text("built")])
        await client.disconnect()
    }

    // MARK: - OAuth Sign-In Exclusion on Requests

    @Test("Request timeout excludes transport OAuth sign-in time via authorizationEnd(of:)")
    func requestTimeoutExcludesOAuthSignIn() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        await transport.beginAuthorization()
        let handle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 2 })

        let resultTask = Task { try await handle.value(timeout: .seconds(5)) }
        try await clock.waitForWaiters(atLeast: 1)

        // Initial 5s passes while OAuth is still active
        clock.advance(by: .seconds(5))
        try await transport.waitForAuthorizationCheck()

        // Interactive sign-in takes 45 seconds
        clock.advance(by: .seconds(45))
        await transport.finishAuthorization(at: clock.now)

        // Fresh 5s window begins after authorization ends
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(3))

        try await transport.enqueueResponse(
            ListTools.response(id: handle.id, result: .init(tools: []))
        )

        let result = try await resultTask.value
        #expect(result.tools.isEmpty)
        await client.disconnect()
    }

    // MARK: - Client.withTimeout & Parent Cancellation

    @Test("Client.withTimeout returns result when operation finishes in time")
    func withTimeoutCompletes() async throws {
        let clock = TestClock()
        let value = try await Client.withTimeout(.seconds(5), sleeper: clock.sleeper) {
            "done"
        }
        #expect(value == "done")
    }

    @Test("Client.withTimeout cancels operation and throws RequestTimeoutError on expiry")
    func withTimeoutExpiresAndCancelsOperation() async throws {
        let clock = TestClock()
        let cancelled = Flag()

        let task = Task {
            try await Client.withTimeout(.seconds(2), sleeper: clock.sleeper) {
                try await withTaskCancellationHandler {
                    try await clock.sleepFor(.seconds(60))
                    return "never"
                } onCancel: {
                    Task { await cancelled.set() }
                }
            }
        }

        // Wait for both the operation sleep and the timeout sleep to park
        try await clock.waitForWaiters(atLeast: 2)
        clock.advance(by: .seconds(2))

        do {
            _ = try await task.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == "operation")
            #expect(error.requestID == nil)
            #expect(error.timeout == .seconds(2))
        }
        #expect(await eventually { await cancelled.isSet })
    }

    @Test("Client.withTimeout handles zero and negative durations safely")
    func withTimeoutNonPositiveDurations() async throws {
        let clock = TestClock()
        do {
            _ = try await Client.withTimeout(.seconds(-3), sleeper: clock.sleeper) {
                try await clock.sleepFor(.seconds(10))
                return 42
            }
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.timeout == .zero)
        }
    }

    @Test("Parent task cancellation throws CancellationError, never RequestTimeoutError")
    func parentTaskCancellationNeverTurnsIntoTimeout() async throws {
        // 1. Inside Client.withTimeout
        let clock1 = TestClock()
        let timeoutTask = Task {
            try await Client.withTimeout(.seconds(10), sleeper: clock1.sleeper) {
                try await clock1.sleepFor(.seconds(60))
                return "never"
            }
        }
        try await clock1.waitForWaiters(atLeast: 2)
        timeoutTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await timeoutTask.value
        }

        // 2. Inside RequestHandle.value(timeout:)
        let clock2 = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock2.sleeper)
        try await connectStateless(client, over: transport)

        let handle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 2 })

        let handleTask = Task { try await handle.value(timeout: .seconds(10)) }
        try await clock2.waitForWaiters(atLeast: 1)
        handleTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await handleTask.value
        }
        await client.disconnect()

        // 3. Inside connect(transport:) with connectTimeout
        let clock3 = TestClock()
        let hungTransport = TimeoutTestTransport(hangConnect: true)
        let connectClient = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.seconds(10))]
        )
        await connectClient.setSleeper(clock3.sleeper)

        let connectTask = Task { try await connectClient.connect(transport: hungTransport) }
        try await clock3.waitForWaiters(atLeast: 1)
        connectTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await connectTask.value
        }
        #expect(await hungTransport.didDisconnect == true)
    }

    // MARK: - Scoped Regression Tests

    @Test("Pre-cancelled task on perform(_:) sends nothing and on RequestHandle.value(timeout:) cancels handle")
    func preCancelledTaskHandling() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(5))]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)
        let baselineSent = await transport.sentData.count

        // 1. Pre-cancelled perform(_:) must throw CancellationError without sending anything
        let preCancelledPerform = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.perform(ListTools.request())
        }
        await #expect(throws: CancellationError.self) {
            _ = try await preCancelledPerform.value
        }
        #expect(await transport.sentData.count == baselineSent)
        #expect(clock.waiterCount == 0)

        // 2. Pre-cancelled RequestHandle.value(timeout:) cancels the in-flight request without starting a timer
        let handle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == baselineSent + 1 })

        let preCancelledHandleWait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await handle.value(timeout: .seconds(5))
        }
        await #expect(throws: CancellationError.self) {
            _ = try await preCancelledHandleWait.value
        }
        #expect(clock.waiterCount == 0)
        #expect(await eventually { await !client.isRequestActive(id: handle.id) })
        #expect(await eventually { await transport.abandonedRequestIDs.contains(handle.id) })

        await client.disconnect()
    }

    @Test("connectTimeout and post-disconnect connect() race never leaves transport connected")
    func connectTimeoutPostDisconnectRaceAndZeroTimeout() async throws {
        actor DelayedConnectTransport: Transport {
            nonisolated let logger = Logger(label: "mcp.test.delayed-connect")
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private(set) var isConnected = false
            private(set) var connectCalls = 0
            private(set) var disconnectCalls = 0
            private var connectGate: CheckedContinuation<Void, Never>?
            private let connectEnteredSignal = TestSignal()

            init() {
                var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
                self.stream = AsyncThrowingStream { continuation = $0 }
                self.continuation = continuation
            }

            func waitForConnectEntered(
                timeout: Duration = .seconds(30),
                sourceLocation: SourceLocation = #_sourceLocation
            ) async throws {
                try await connectEnteredSignal.wait(
                    timeout: timeout, description: "connect", sourceLocation: sourceLocation
                )
            }

            func finishConnect() {
                connectGate?.resume()
                connectGate = nil
            }

            func connect() async throws {
                connectCalls += 1
                connectEnteredSignal.signal()
                // Simulates a transport whose connect() returns after connectTimeout disconnected it.
                await withCheckedContinuation { connectGate = $0 }
                isConnected = true
            }

            func disconnect() async {
                disconnectCalls += 1
                isConnected = false
                continuation.finish()
            }

            func send(_ data: Data, options: TransportSendOptions) async throws {}
            func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }
        }

        // 1. connect() finishing after connectTimeout triggers second disconnect
        let clock = TestClock()
        let delayed = DelayedConnectTransport()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.seconds(1))]
        )
        await client.setSleeper(clock.sleeper)

        let connectTask = Task { try await client.connect(transport: delayed) }
        try await delayed.waitForConnectEntered()
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(1))

        await #expect(throws: RequestTimeoutError.self) {
            _ = try await connectTask.value
        }
        #expect(await delayed.disconnectCalls == 1)

        // Release transport.connect() after timeout; openConnection must disconnect it again
        await delayed.finishConnect()
        #expect(
            await eventually {
                let disconnects = await delayed.disconnectCalls
                let connected = await delayed.isConnected
                return disconnects >= 2 && !connected
            }
        )
        #expect(await client.isConnected == false)

        // 2. Zero connectTimeout with pre-cancelled parent throws CancellationError, never connecting transport
        let zeroClock = TestClock()
        let untouched = DelayedConnectTransport()
        let zeroClient = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.zero)]
        )
        await zeroClient.setSleeper(zeroClock.sleeper)

        let preCancelledConnect = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await zeroClient.connect(transport: untouched)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await preCancelledConnect.value
        }
        #expect(await untouched.connectCalls == 0)
        #expect(await untouched.isConnected == false)

        // 3. Parent cancellation racing with connectTimeout expiry throws CancellationError
        let raceClock = TestClock()
        let raceTransport = TimeoutTestTransport(hangConnect: true)
        let raceClient = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.seconds(2))]
        )
        await raceClient.setSleeper(raceClock.sleeper)

        let raceTask = Task { try await raceClient.connect(transport: raceTransport) }
        try await raceClock.waitForWaiters(atLeast: 1)
        raceTask.cancel()
        raceClock.advance(by: .seconds(2))
        await #expect(throws: CancellationError.self) {
            _ = try await raceTask.value
        }
        #expect(await raceTransport.didDisconnect == true)
    }

    @Test("Response before timeout sends no cancellation, and late response after timeout is cleanly ignored")
    func responseBeforeAndAfterTimeoutRace() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        // 1. Response arrives before timeout -> no abandonRequest / notifications/cancelled even after advancing clock
        let fastHandle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 2 })
        let fastWait = Task { try await fastHandle.value(timeout: .seconds(5)) }
        try await clock.waitForWaiters(atLeast: 1)

        try await transport.enqueueResponse(ListTools.response(id: fastHandle.id, result: .init(tools: [])))
        let fastResult = try await fastWait.value
        #expect(fastResult.tools.isEmpty)
        clock.advance(by: .seconds(10))
        #expect(await transport.abandonedRequestIDs.isEmpty)

        // 2. Timeout fires, then a late response arrives -> ignored without error, subsequent request succeeds
        let slowHandle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 3 })
        let slowWait = Task { try await slowHandle.value(timeout: .seconds(2)) }
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(2))

        await #expect(throws: RequestTimeoutError.self) {
            _ = try await slowWait.value
        }
        #expect(await eventually { await transport.abandonedRequestIDs == [slowHandle.id] })

        // Deliver late response for the timed-out request
        try await transport.enqueueResponse(ListTools.response(id: slowHandle.id, result: .init(tools: [])))

        // Next request on the same client works cleanly
        let nextHandle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 4 })
        try await transport.enqueueResponse(
            ListTools.response(
                id: nextHandle.id,
                result: .init(tools: [Tool(name: "healthy", description: "ok", inputSchema: ["type": "object"])])
            )
        )
        let nextResult = try await nextHandle.value(timeout: .seconds(5))
        #expect(nextResult.tools.map(\.name) == ["healthy"])

        await client.disconnect()
    }

    @Test("Progress tracking cleans up on completion, timeout, explicit cancel, and disconnect")
    func progressTrackingCleanup() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        // (a) Normal completion
        let tokenA = ProgressToken.string("cleanup-a")
        let handleA = try await client.startToolCall(name: "t", meta: Metadata(progressToken: tokenA))
        try await transport.enqueueNotification(ProgressNotification.message(.init(progressToken: tokenA, progress: 1)))
        #expect(await eventually { await client.lastProgress(for: handleA.id) != nil })
        try await transport.enqueueResponse(CallTool.response(id: handleA.id, result: .text("ok")))
        _ = try await handleA.value
        #expect(await client.lastProgress(for: handleA.id) == nil)

        // (b) Timeout expiry
        let tokenB = ProgressToken.string("cleanup-b")
        let handleB = try await client.startToolCall(name: "t", meta: Metadata(progressToken: tokenB))
        let waitB = Task { try await handleB.value(timeout: RequestTimeout(.seconds(2), resetsOnProgress: true)) }
        try await clock.waitForWaiters(atLeast: 1)
        try await transport.enqueueNotification(ProgressNotification.message(.init(progressToken: tokenB, progress: 1)))
        #expect(await eventually { await client.lastProgress(for: handleB.id) != nil })
        clock.advance(by: .seconds(2))
        await #expect(throws: RequestTimeoutError.self) { _ = try await waitB.value }
        #expect(await client.lastProgress(for: handleB.id) == nil)

        // (c) Explicit handle.cancel()
        let tokenC = ProgressToken.string("cleanup-c")
        let handleC = try await client.startToolCall(name: "t", meta: Metadata(progressToken: tokenC))
        try await transport.enqueueNotification(ProgressNotification.message(.init(progressToken: tokenC, progress: 1)))
        #expect(await eventually { await client.lastProgress(for: handleC.id) != nil })
        await handleC.cancel(reason: "done")
        #expect(await client.lastProgress(for: handleC.id) == nil)

        // (d) client.disconnect()
        let tokenD = ProgressToken.string("cleanup-d")
        let handleD = try await client.startToolCall(name: "t", meta: Metadata(progressToken: tokenD))
        try await transport.enqueueNotification(ProgressNotification.message(.init(progressToken: tokenD, progress: 1)))
        #expect(await eventually { await client.lastProgress(for: handleD.id) != nil })
        await client.disconnect()
        #expect(await client.lastProgress(for: handleD.id) == nil)
    }

    @Test("Multi-round-trip excludes slow elicitation handler time while server latency still counts, and parent cancellation throws CancellationError")
    func multiRoundTripExcludesLocalInputAndRespectsParentCancellation() async throws {
        // 1. Slow elicitation handler time (20s) is excluded from a 5s requestTimeout,
        //    while Round 1 (3s) + Round 2 (2s) server latency still triggers timeout at exact t=25s.
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(5))]
        )
        await client.setSleeper(clock.sleeper)

        let handlerStarted = Flag()
        let elicitationGate = TestAsyncGate()
        defer { Task { await elicitationGate.release() } }
        await client.setElicitationHandler { _, _ in
            await handlerStarted.set()
            await elicitationGate.wait()
            return .accept(["ok": .bool(true)])
        }

        try await connectStateless(client, over: transport)

        let callTask = Task { try await client.callTool(name: "deploy") }
        #expect(await eventually { await transport.sentData.count == 2 })
        try await clock.waitForWaiters(atLeast: 1)

        // Round 1 spends 3s of server latency, then returns input_required -> enters elicitation handler
        clock.advance(by: .seconds(3))
        let sent = await transport.sentMessages()
        let callID = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(try #require(sent[1]["id"])))
        try await transport.enqueueResponse(
            CallTool.response(
                id: callID,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Deploy?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "state-1"
                    )
                )
            )
        )
        #expect(await eventually { await handlerStarted.isSet })

        // At t=5s (initial 5s deadline), timeout watchdog wakes and suspends waiting for elicitation
        clock.advance(by: .seconds(2))
        #expect(await eventually { await client.localInputWaiterCount == 1 })

        // User takes another 18s (20s total inside elicitation, t=3..23s): request must remain active!
        clock.advance(by: .seconds(18))
        #expect(await client.isRequestActive(id: callID) == true)

        // User completes elicitation at t=23s -> Round 2 is dispatched with 2s of server budget left
        await elicitationGate.release()
        #expect(await eventually { await transport.sentData.count == 3 })
        try await clock.waitForWaiters(atLeast: 1)

        // At t=24s (4s total server latency): still active
        clock.advance(by: .seconds(1))
        #expect(await client.isRequestActive(id: callID) == true)

        // At t=25s (exact 5s server latency: 3s Round 1 + 2s Round 2): MUST expire!
        clock.advance(by: .seconds(1))
        do {
            _ = try await callTask.value
            Issue.record("Expected RequestTimeoutError after 5s of server latency")
        } catch let error as RequestTimeoutError {
            #expect(error.method == CallTool.name)
            #expect(error.requestID == callID)
            #expect(error.timeout == .seconds(5))
        }
        await client.disconnect()

        // 2. Parent task cancellation during slow elicitation cancels handler and throws CancellationError
        let cancelClock = TestClock()
        let cancelTransport = TimeoutTestTransport(abandonReturnsTrue: true)
        let cancelClient = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(4))]
        )
        await cancelClient.setSleeper(cancelClock.sleeper)

        let cancelHandlerStarted = Flag()
        let cancelHandlerCancelled = Flag()
        await cancelClient.setElicitationHandler { _, _ in
            await cancelHandlerStarted.set()
            return try await withTaskCancellationHandler {
                try await cancelClock.sleepFor(.seconds(60))
                return .decline
            } onCancel: {
                Task { await cancelHandlerCancelled.set() }
            }
        }
        try await connectStateless(cancelClient, over: cancelTransport)

        let cancelCallTask = Task { try await cancelClient.callTool(name: "deploy") }
        #expect(await eventually { await cancelTransport.sentData.count == 2 })
        try await cancelClock.waitForWaiters(atLeast: 1)

        let cancelSent = await cancelTransport.sentMessages()
        let cancelCallID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(cancelSent[1]["id"]))
        )
        try await cancelTransport.enqueueResponse(
            CallTool.response(
                id: cancelCallID,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Deploy?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "state-cancel"
                    )
                )
            )
        )
        #expect(await eventually { await cancelHandlerStarted.isSet })
        try await cancelClock.waitForWaiters(atLeast: 2)

        // Advance past requestTimeout so watchdog is suspended on local input handler
        cancelClock.advance(by: .seconds(4))
        #expect(await eventually { await cancelClient.localInputWaiterCount == 1 })

        // Cancel parent task -> must cancel elicitation handler and throw CancellationError, never RequestTimeoutError
        cancelCallTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelCallTask.value
        }
        #expect(await eventually { await cancelHandlerCancelled.isSet })
        #expect(await eventually { await cancelClient.localInputWaiterCount == 0 })
        await cancelClient.disconnect()
    }

    @Test("TaskHandle.result() preserves remote server task on RequestTimeoutError without sending tasks/cancel")
    func taskHandlePreservesRemoteTaskOnRequestTimeout() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .tasks(minimumPollInterval: .milliseconds(1), defaultPollInterval: .milliseconds(1)),
                .requestTimeout(.seconds(2)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        // Start from a .working snapshot so Client.drive(_:) enters the poll loop's
        // do/catch block and exercises abandon(_:after:) when tasks/get times out.
        let workingSnapshot = TaskSnapshot(
            taskID: "task-remote-1",
            status: .working,
            createdAt: Date(),
            pollInterval: .milliseconds(1)
        )
        let handle = client.taskHandle(for: workingSnapshot)
        let driveTask = Task { try await handle.result() }

        #expect(await eventually {
            await transport.sentMessages().contains { $0["method"]?.stringValue == GetTask.name }
        })
        try await clock.waitForWaiters(atLeast: 1)

        clock.advance(by: .seconds(2))

        do {
            _ = try await driveTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == GetTask.name)
            #expect(error.timeout == .seconds(2))
        }

        // Verify tasks/cancel was NOT sent (let any background tasks settle via a round-trip)
        let pingTask = Task { try await client.ping() }
        #expect(await eventually { await transport.sentData.count >= 3 })
        let allSent = await transport.sentMessages()
        let pingID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(allSent.last?["id"]))
        )
        try await transport.enqueueResponse(
            DiscoverServer.response(
                id: pingID,
                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
            )
        )
        try await pingTask.value

        let methods = await transport.sentMessages().compactMap { $0["method"]?.stringValue }
        #expect(!methods.contains(CancelTask.name))

        await client.disconnect()
    }

    @Test("RequestTimeout clamps negative values when mutated after initialization")
    func requestTimeoutMutationClamping() {
        var timeout = RequestTimeout(.seconds(10), resetsOnProgress: true, maximumTotalDuration: .seconds(30))
        timeout.duration = .seconds(-5)
        #expect(timeout.duration == .zero)
        timeout.maximumTotalDuration = .milliseconds(-1)
        #expect(timeout.maximumTotalDuration == .zero)
        timeout.maximumTotalDuration = nil
        #expect(timeout.maximumTotalDuration == nil)
    }

    // MARK: - Concurrency, Lifecycle, and Edge-Case Regression Tests

    @Test("Timed-out connect whose initialize or discover resumes late does not corrupt reconnect")
    func timedOutConnectDoesNotCorruptSubsequentReconnect() async throws {
        // 1. Handshake `_initialize` path: response arrives, `didNegotiate` suspends until after timeout + reconnect
        let clock = TestClock()
        let staleTransport = TimeoutTestTransport(blockDidNegotiate: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .connectTimeout(.seconds(2))]
        )
        await client.setSleeper(clock.sleeper)

        let staleConnect = Task { try await client.connect(transport: staleTransport) }
        #expect(await eventually { await staleTransport.sentData.count == 1 })
        try await clock.waitForWaiters(atLeast: 1)

        let staleInitID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await staleTransport.sentMessages().first?["id"]))
        )
        try await staleTransport.enqueueResponse(
            Initialize.response(
                id: staleInitID,
                result: .init(
                    protocolVersion: Version.v2025_06_18,
                    capabilities: [.tools, .resources],
                    serverInfo: Implementation(name: "stale-server", version: "0.1"),
                    instructions: "stale"
                )
            )
        )
        try await staleTransport.waitForDidNegotiateEntered()

        // Timeout fires while stale workTask is suspended in didNegotiate
        clock.advance(by: .seconds(2))
        await #expect(throws: RequestTimeoutError.self) {
            _ = try await staleConnect.value
        }

        // Reconnect to a fresh server on a new transport
        let freshTransport = TimeoutTestTransport()
        let freshConnect = Task { try await client.connect(transport: freshTransport) }
        #expect(await eventually { await freshTransport.sentData.count == 1 })
        let freshInitID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await freshTransport.sentMessages().first?["id"]))
        )
        try await freshTransport.enqueueResponse(
            Initialize.response(
                id: freshInitID,
                result: .init(
                    protocolVersion: Version.v2025_11_25,
                    capabilities: [.prompts],
                    serverInfo: Implementation(name: "fresh-server", version: "2.0"),
                    instructions: "fresh"
                )
            )
        )
        let freshInfo = try await freshConnect.value
        #expect(freshInfo.protocolVersion == Version.v2025_11_25)
        #expect(freshInfo.serverInfo?.name == "fresh-server")

        // Now release staleTransport's didNegotiate; stale workTask must bail without mutating state or notifying
        await staleTransport.releaseDidNegotiate()

        // Perform a ping on freshTransport so any queued tasks on the Client actor drain
        let pingTask = Task { try await client.ping() }
        #expect(await eventually {
            await freshTransport.sentMessages().contains { $0["method"]?.stringValue == Ping.name }
        })
        let pingID = try JSONDecoder().decode(
            ID.self,
            from: JSONEncoder().encode(
                try #require(await freshTransport.sentMessages().first { $0["method"]?.stringValue == Ping.name }?["id"])
            )
        )
        try await freshTransport.enqueueResponse(Ping.response(id: pingID))
        try await pingTask.value

        let currentInfo = await client.connectionInfo
        #expect(currentInfo?.protocolVersion == Version.v2025_11_25)
        #expect(currentInfo?.capabilities == [.prompts])
        #expect(currentInfo?.serverInfo?.name == "fresh-server")
        #expect(await client.negotiatedProtocolVersion == Version.v2025_11_25)
        #expect(await client.serverCapabilities == [.prompts])

        // freshTransport must have received exactly one notifications/initialized
        let freshInitializedCount = await freshTransport.sentMessages().filter {
            $0["method"]?.stringValue == InitializedNotification.name
        }.count
        #expect(freshInitializedCount == 1)
        await client.disconnect()

        // 2. Stateless `adopt` path: server/discover suspends in didNegotiate until after timeout + reconnect
        let clock2 = TestClock()
        let staleStateless = TimeoutTestTransport(blockDidNegotiate: true)
        let client2 = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28), .connectTimeout(.seconds(2))]
        )
        await client2.setSleeper(clock2.sleeper)

        let staleDiscoverConnect = Task { try await client2.connect(transport: staleStateless) }
        #expect(await eventually { await staleStateless.sentData.count == 1 })
        try await clock2.waitForWaiters(atLeast: 1)
        let staleDiscoverID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await staleStateless.sentMessages().first?["id"]))
        )
        try await staleStateless.enqueueResponse(
            DiscoverServer.response(
                id: staleDiscoverID,
                result: .init(
                    supportedVersions: [Version.v2026_07_28],
                    capabilities: [.tools],
                    instructions: "stale-stateless"
                )
            )
        )
        try await staleStateless.waitForDidNegotiateEntered()
        clock2.advance(by: .seconds(2))
        await #expect(throws: RequestTimeoutError.self) {
            _ = try await staleDiscoverConnect.value
        }

        let freshStateless = TimeoutTestTransport()
        let freshStatelessConnect = Task { try await client2.connect(transport: freshStateless) }
        #expect(await eventually { await freshStateless.sentData.count == 1 })
        let freshDiscoverID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await freshStateless.sentMessages().first?["id"]))
        )
        try await freshStateless.enqueueResponse(
            DiscoverServer.response(
                id: freshDiscoverID,
                result: .init(
                    supportedVersions: [Version.v2026_07_28],
                    capabilities: [.prompts],
                    instructions: "fresh-stateless"
                )
            )
        )
        _ = try await freshStatelessConnect.value
        await staleStateless.releaseDidNegotiate()

        #expect(await client2.connectionInfo?.instructions == "fresh-stateless")
        #expect(await client2.serverCapabilities == [.prompts])
        await client2.disconnect()
    }

    @Test("3-round MRTR with resetsOnProgress preserves progress tracking across Round 2 into Round 3")
    func multiRoundTripThreeRoundsPreservesProgressTracking() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        await client.setElicitationHandler { _, _ in
            .accept(["ok": .bool(true)])
        }
        try await connectStateless(client, over: transport)

        let token = ProgressToken.string("mrtr-3-round")
        let handle = try await client.startToolCall(
            name: "wizard",
            meta: Metadata(progressToken: token)
        )
        #expect(await eventually { await transport.sentData.count == 2 })

        let progressCollector = Task<[Double], Never> {
            var values: [Double] = []
            for await update in handle.progress {
                values.append(update.progress)
            }
            return values
        }

        let resultTask = Task {
            try await handle.value(
                timeout: RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(20))
            )
        }
        try await clock.waitForWaiters(atLeast: 1)

        // Round 1 completes at t+1s with input_required -> triggers Round 2
        clock.advance(by: .seconds(1))
        try await transport.enqueueResponse(
            CallTool.response(
                id: handle.id,
                result: .inputRequired(
                    .requests(
                        [
                            "step1": .elicitation(
                                message: "Step 1?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "state-1"
                    )
                )
            )
        )
        #expect(await eventually { await transport.sentData.count == 3 })
        let round2ID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await transport.sentMessages()[2]["id"]))
        )

        // During Round 2 (t+3s): progress #1 arrives (extends inactivity deadline to t+8s)
        clock.advance(by: .seconds(2))
        let progress1Time = clock.now
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 1, total: 3))
        )
        #expect(await eventually { await client.lastProgress(for: handle.id) == progress1Time })

        // Round 2 completes at t+4s with another input_required -> triggers Round 3!
        // Progress tracking must NOT be wiped when Round 2 finishes.
        clock.advance(by: .seconds(1))
        try await transport.enqueueResponse(
            CallTool.response(
                id: round2ID,
                result: .inputRequired(
                    .requests(
                        [
                            "step2": .elicitation(
                                message: "Step 2?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "state-2"
                    )
                )
            )
        )
        #expect(await eventually { await transport.sentData.count == 4 })
        let round3ID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await transport.sentMessages()[3]["id"]))
        )

        // t+5s: initial deadline wakes, sees Round 2 progress (t+3s), re-arms for t+8s
        clock.advance(by: .seconds(1))
        try await clock.waitForWaiters(atLeast: 1)

        // During Round 3 (t+7s): progress #2 arrives (extends inactivity deadline to t+12s)
        clock.advance(by: .seconds(2))
        let progress2Time = clock.now
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 2, total: 3))
        )
        #expect(await eventually { await client.lastProgress(for: handle.id) == progress2Time })

        // t+8s: timer wakes, sees Round 3 progress (t+7s), re-arms for t+12s
        clock.advance(by: .seconds(1))
        try await clock.waitForWaiters(atLeast: 1)

        // t+10s (past t+8s, within t+12s): Round 3 returns final result
        clock.advance(by: .seconds(2))
        try await transport.enqueueResponse(
            CallTool.response(id: round3ID, result: .text("all-three-rounds-done"))
        )

        let result = try await resultTask.value
        #expect(result.content == [.text("all-three-rounds-done")])
        #expect(await progressCollector.value == [1, 2])
        #expect(await eventually { await client.lastProgress(for: handle.id) == nil })

        await client.disconnect()
    }

    @Test("Timeout expiry racing with task cancellation still delivers wire cancellation and handles unsent")
    func timeoutAndCancellationRaceDeliversWireCancellationAndHandlesUnsent() async throws {
        // 1. Sent single request on handshake transport: cancel resolves ResponseSlot before expirePendingRequest runs
        let handshakeTransport = MockTransport()
        let handshakeClient = Client(name: "test", version: "1.0", configuration: .handshake)
        try await connectAnsweringInitialize(handshakeClient, over: handshakeTransport)

        let handle = try await handshakeClient.send(ListTools.request())
        try await handshakeTransport.waitForSentMessages(count: 3)
        let attached1 = TestSignal()
        let waitTask = Task { try await handle.awaitValue(onAttached: { attached1.signal() }) }
        try await attached1.wait(description: "handshake handle.awaitValue cancellation handler")
        #expect(await eventually { await handshakeClient.isRequestWaiterReady(id: handle.id) })

        let didTimeout1 = TimeoutState()
        await handshakeClient.triggerCancelThenExpireRace(
            id: handle.id,
            method: ListTools.name,
            cancelTask: { waitTask.cancel() },
            didTimeout: didTimeout1
        )
        await #expect(throws: CancellationError.self) {
            _ = try await waitTask.value
        }
        #expect(didTimeout1.timedOutDuration == nil)

        // Exactly one notifications/cancelled with reason "Cancelled" must be sent
        #expect(
            await eventually {
                let messages = await handshakeTransport.sentData.compactMap {
                    (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue
                }
                let cancels = messages.filter { $0["method"]?.stringValue == CancelledNotification.name }
                guard cancels.count == 1,
                    let params = cancels.first?["params"]?.objectValue,
                    params["reason"]?.stringValue == "Cancelled"
                else { return false }
                let cancelledID = try? JSONDecoder().decode(
                    ID.self, from: JSONEncoder().encode(params["requestId"] ?? .null)
                )
                return cancelledID == handle.id
            }
        )
        await handshakeClient.disconnect()

        // 2. Sent MRTR request on stateless transport: race still invokes abandonRequest and does not record didTimeout
        let statelessTransport = TimeoutTestTransport(abandonReturnsTrue: true)
        let statelessClient = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        try await connectStateless(statelessClient, over: statelessTransport)

        let mrtrHandle = try await statelessClient.startToolCall(name: "slow_tool")
        #expect(await eventually { await statelessTransport.sentData.count == 2 })
        let attached2 = TestSignal()
        let mrtrWait = Task { try await mrtrHandle.awaitValue(onAttached: { attached2.signal() }) }
        try await attached2.wait(description: "MRTR handle.awaitValue cancellation handler")
        #expect(await eventually { await statelessClient.isRequestWaiterReady(id: mrtrHandle.id) })

        let didTimeout2 = TimeoutState()
        await statelessClient.triggerCancelThenExpireRace(
            id: mrtrHandle.id,
            method: CallTool.name,
            cancelTask: { mrtrWait.cancel() },
            didTimeout: didTimeout2
        )
        await #expect(throws: CancellationError.self) {
            _ = try await mrtrWait.value
        }
        #expect(didTimeout2.timedOutDuration == nil)
        #expect(await eventually { await statelessTransport.abandonedRequestIDs == [mrtrHandle.id] })
        await statelessClient.disconnect()

        // 3. Unsent request (registered inside withBatch before flush): removed from unsent without wire cancel
        let batchTransport = MockTransport()
        let batchClient = Client(name: "test", version: "1.0", configuration: .handshake)
        try await connectAnsweringInitialize(batchClient, over: batchTransport)

        var unsentHandle: RequestHandle<ListTools.Result>?
        try await batchClient.withBatch { batch in
            let added = try await batch.add(ListTools.request())
            unsentHandle = added
            let attached3 = TestSignal()
            let unsentWait = Task { try await added.awaitValue(onAttached: { attached3.signal() }) }
            try await attached3.wait(description: "batch handle.awaitValue cancellation handler")
            #expect(await eventually { await batchClient.isRequestWaiterReady(id: added.id) })

            let didTimeout3 = TimeoutState()
            await batchClient.triggerCancelThenExpireRace(
                id: added.id,
                method: ListTools.name,
                cancelTask: { unsentWait.cancel() },
                didTimeout: didTimeout3
            )
            await #expect(throws: CancellationError.self) {
                _ = try await unsentWait.value
            }
            #expect(didTimeout3.timedOutDuration == nil)
        }
        #expect(unsentHandle != nil)
        // Batch flush must send neither the cancelled request nor notifications/cancelled (still only init + initialized)
        let sentCount = await batchTransport.sentData.count
        #expect(sentCount == 2)
        await batchClient.disconnect()
    }

    @Test("Explicit handle.cancel() and server notifications/cancelled on MRTR throw CancellationError, never timeout")
    func explicitAndServerCancellationOfMRTRNeverReportedAsTimeout() async throws {
        // 1. Explicit handle.cancel() while MRTR is between rounds
        let clock1 = TestClock()
        let transport1 = TimeoutTestTransport(abandonReturnsTrue: true)
        let client1 = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client1.setSleeper(clock1.sleeper)
        let handlerStarted = Flag()
        await client1.setElicitationHandler { _, _ in
            await handlerStarted.set()
            try await clock1.sleepFor(.seconds(60))
            return .decline
        }
        try await connectStateless(client1, over: transport1)

        let handle1 = try await client1.startToolCall(name: "wizard")
        #expect(await eventually { await transport1.sentData.count == 2 })
        let wait1 = Task { try await handle1.value(timeout: .seconds(4)) }
        try await clock1.waitForWaiters(atLeast: 1)

        try await transport1.enqueueResponse(
            CallTool.response(
                id: handle1.id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Proceed?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "s1"
                    )
                )
            )
        )
        #expect(await eventually { await handlerStarted.isSet })
        try await clock1.waitForWaiters(atLeast: 2)

        await handle1.cancel(reason: "user stopped")
        #expect(await client1.isRequestActive(id: handle1.id) == false)
        // Advance clock past timeout right as cancel completes
        clock1.advance(by: .seconds(10))

        await #expect(throws: CancellationError.self) {
            _ = try await wait1.value
        }
        await client1.disconnect()

        // 2. Server-sent notifications/cancelled for Round 2 ID while MRTR awaits value(timeout:)
        let clock2 = TestClock()
        let transport2 = TimeoutTestTransport(abandonReturnsTrue: true)
        let client2 = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client2.setSleeper(clock2.sleeper)
        await client2.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
        try await connectStateless(client2, over: transport2)

        let handle2 = try await client2.startToolCall(name: "wizard")
        #expect(await eventually { await transport2.sentData.count == 2 })
        let wait2 = Task { try await handle2.value(timeout: .seconds(4)) }
        try await clock2.waitForWaiters(atLeast: 1)

        try await transport2.enqueueResponse(
            CallTool.response(
                id: handle2.id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Proceed?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "s1"
                    )
                )
            )
        )
        #expect(await eventually { await transport2.sentData.count == 3 })
        let round2ID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await transport2.sentMessages()[2]["id"]))
        )

        // Server cancels Round 2
        try await transport2.enqueueNotification(
            CancelledNotification.message(.init(requestID: round2ID, reason: "Server aborted"))
        )
        #expect(await eventually { await !client2.isRequestActive(id: handle2.id) })
        clock2.advance(by: .seconds(10))

        await #expect(throws: CancellationError.self) {
            _ = try await wait2.value
        }
        await client2.disconnect()

        // 3. Cancelling a Round 2+ MRTR request via its Round 2 wire ID resolves the root ID,
        //    clears root progress tracking, marks root cancelled, and prevents a racing timeout
        //    expiration on the root ID from recording didTimeout.
        let clock3 = TestClock()
        let transport3 = TimeoutTestTransport(abandonReturnsTrue: true)
        let client3 = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client3.setSleeper(clock3.sleeper)
        await client3.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
        try await connectStateless(client3, over: transport3)

        let token3 = ProgressToken.string("round2-cancel-progress")
        let handle3 = try await client3.startToolCall(name: "wizard", meta: Metadata(progressToken: token3))
        #expect(await eventually { await transport3.sentData.count == 2 })

        clock3.advance(by: .seconds(1))
        try await transport3.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token3, progress: 0.5, total: 1.0))
        )
        #expect(await eventually { await client3.lastProgress(for: handle3.id) != nil })

        try await transport3.enqueueResponse(
            CallTool.response(
                id: handle3.id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Proceed?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "s1"
                    )
                )
            )
        )
        #expect(await eventually { await transport3.sentData.count == 3 })
        let round2ID3 = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await transport3.sentMessages()[2]["id"]))
        )
        #expect(round2ID3 != handle3.id)

        // Cancel using the Round 2 wire ID (mirroring cancelCancelledTask(retry.id)) and immediately
        // race expirePendingRequest on the root ID.
        try await client3.cancelRequest(round2ID3, reason: "Cancelled")
        #expect(await client3.lastProgress(for: handle3.id) == nil)

        let racingDidTimeout = TimeoutState()
        await client3.expirePendingRequest(
            id: handle3.id,
            method: CallTool.name,
            timeout: .seconds(4),
            cancelsOnTimeout: true,
            didTimeout: racingDidTimeout
        )
        #expect(racingDidTimeout.timedOutDuration == nil)

        await #expect(throws: CancellationError.self) {
            _ = try await handle3.value
        }
        await client3.disconnect()
    }

    @Test("Timeout cancellation across disconnect and reconnect never cancels on the new transport")
    func timeoutCancellationAcrossReconnectNeverCancelsNewTransport() async throws {
        let clock = TestClock()
        // abandonReturnsTrue == false forces fallback to notifyTimeoutCancellation after abandonRequest resumes
        let oldTransport = TimeoutTestTransport(abandonReturnsTrue: false, blockAbandon: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(2))]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: oldTransport)

        let timedOutCall = Task { try await client.listTools() }
        #expect(await eventually { await oldTransport.sentData.count == 2 })
        try await clock.waitForWaiters(atLeast: 1)

        // Fire timeout -> pending resumes with RequestTimeoutError while sendTimeoutCancellation parks in abandonRequest
        clock.advance(by: .seconds(2))
        await #expect(throws: RequestTimeoutError.self) {
            _ = try await timedOutCall.value
        }
        try await oldTransport.waitForAbandonEntered()

        // Disconnect and reconnect to a brand-new transport before old abandonRequest returns
        await client.disconnect()
        let newTransport = TimeoutTestTransport(abandonReturnsTrue: false)
        try await connectStateless(client, over: newTransport)

        // Now release oldTransport.abandonRequest; stale sendTimeoutCancellation must NOT notify newTransport
        await oldTransport.releaseAbandon()

        // Drain the actor with a real round-trip on newTransport
        let pingTask = Task { try await client.ping() }
        #expect(await eventually { await newTransport.sentData.count == 2 })
        let pingID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await newTransport.sentMessages().last?["id"]))
        )
        try await newTransport.enqueueResponse(
            DiscoverServer.response(
                id: pingID,
                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
            )
        )
        try await pingTask.value

        let newMethods = await newTransport.sentMessages().compactMap { $0["method"]?.stringValue }
        #expect(!newMethods.contains(CancelledNotification.name))
        #expect(await newTransport.abandonedRequestIDs.isEmpty)
        await client.disconnect()
    }

    @Test("HTTPClientTransport retains authorizationEnd after POST ends, and connect/MRTR preserve it across steps")
    func authorizationEndRetainedAfterPostAndPreservedAcrossFallbackAndMRTR() async throws {
        // 1. HTTPClientTransport retains authorizationEnd(of:) after POST completes and clears it on disconnect()
        #if swift(>=6.1)
            let (session, key) = makeIsolatedSession()
            let endpoint = URL(string: "https://example.com/mcp")!
            let request = Ping.request()
            let responseBody = try JSONEncoder().encode(Ping.response(id: request.id))
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let httpResponse = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (httpResponse, responseBody)
            }

            let authEndClock = TestClock()
            let httpTransport = HTTPClientTransport(
                endpoint: endpoint,
                session: session,
                opensStandaloneStream: false,
                requestModifier: { req in
                    authEndClock.advance(by: .milliseconds(10))
                    req.setValue("Bearer token", forHTTPHeaderField: "Authorization")
                }
            )
            await httpTransport.setClock { authEndClock.now }
            try await httpTransport.connect()
            try await httpTransport.send(try JSONEncoder().encode(request))
            // POST has already finished; authorizationEnd(of:) must still report the completed timestamp
            let recordedEnd = await httpTransport.authorizationEnd(of: request.id)
            #expect(recordedEnd == authEndClock.now)
            await httpTransport.disconnect()
            // disconnect() clears retained timestamps
            #expect(await httpTransport.authorizationEnd(of: request.id) == nil)
        #endif

        // 2. connectTimeout preserves OAuth authorizationEnd across server/discover -> initialize fallback
        let clock = TestClock()
        let fallbackTransport = TimeoutTestTransport()
        await fallbackTransport.enablePerIDAuthorization()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.automatic, .connectTimeout(.seconds(5))]
        )
        await client.setSleeper(clock.sleeper)

        let connectTask = Task { try await client.connect(transport: fallbackTransport) }
        #expect(await eventually { await fallbackTransport.sentData.count == 1 })
        try await clock.waitForWaiters(atLeast: 1)

        // server/discover spends 4s in OAuth, finishes auth at t+4s, then gets -32601 -> falls back to initialize
        clock.advance(by: .seconds(4))
        let discoverID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await fallbackTransport.sentMessages().first?["id"]))
        )
        await fallbackTransport.setAuthorizationEnd(clock.now, for: discoverID)
        try await fallbackTransport.enqueueResponse(
            DiscoverServer.response(id: discoverID, error: .methodNotFound("server/discover not supported"))
        )
        // Wait for initialize to be sent (initialize has nil authorizationEnd)
        #expect(await eventually { await fallbackTransport.sentData.count == 2 })
        let initID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await fallbackTransport.sentMessages()[1]["id"]))
        )

        // t+5s: connectTimeout timer wakes for the first time during initialize; must honor discover's t+4s auth end -> re-arm for t+9s
        clock.advance(by: .seconds(1))
        try await clock.waitForWaiters(atLeast: 1)

        // t+7s (past original 5s, within 9s): initialize responds -> connect succeeds!
        clock.advance(by: .seconds(2))
        try await fallbackTransport.enqueueResponse(
            Initialize.response(
                id: initID,
                result: .init(
                    protocolVersion: Version.v2025_11_25,
                    capabilities: .init(),
                    serverInfo: Implementation(name: "legacy", version: "1.0")
                )
            )
        )
        let info = try await connectTask.value
        #expect(info.protocolVersion == Version.v2025_11_25)
        await client.disconnect()

        // 3. MRTR preserves Round 1 authorizationEnd when timer first wakes during Round 2
        let clock2 = TestClock()
        let mrtrTransport = TimeoutTestTransport(abandonReturnsTrue: true)
        await mrtrTransport.enablePerIDAuthorization()
        let client2 = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client2.setSleeper(clock2.sleeper)
        await client2.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
        try await connectStateless(client2, over: mrtrTransport)

        let handle = try await client2.startToolCall(name: "auth_wizard")
        #expect(await eventually { await mrtrTransport.sentData.count == 2 })
        let callTask = Task { try await handle.value(timeout: .seconds(5)) }
        try await clock2.waitForWaiters(atLeast: 1)

        // Round 1 finishes OAuth at t+4s and immediately returns inputRequired -> Round 2 starts (nil authEnd)
        clock2.advance(by: .seconds(4))
        await mrtrTransport.setAuthorizationEnd(clock2.now, for: handle.id)
        try await mrtrTransport.enqueueResponse(
            CallTool.response(
                id: handle.id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Continue?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "r1"
                    )
                )
            )
        )
        #expect(await eventually { await mrtrTransport.sentData.count == 3 })
        let round2ID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await mrtrTransport.sentMessages()[2]["id"]))
        )

        // t+5s: timer wakes during Round 2, sees Round 1's authEnd at t+4s, re-arms for t+9s
        clock2.advance(by: .seconds(1))
        try await clock2.waitForWaiters(atLeast: 1)

        // t+7s (past original 5s, within 9s): Round 2 responds -> succeeds!
        clock2.advance(by: .seconds(2))
        try await mrtrTransport.enqueueResponse(CallTool.response(id: round2ID, result: .text("authorized")))
        let toolResult = try await callTask.value
        #expect(toolResult.content == [.text("authorized")])
        await client2.disconnect()
    }

    @Test("connectTimeout expiring during server/discover sends zero notifications/cancelled")
    func connectTimeoutDuringDiscoverySendsNoWireCancellation() async throws {
        for mode in [Client.ProtocolMode.automatic, .stateless(version: Version.v2026_07_28)] {
            let clock = TestClock()
            // abandonReturnsTrue == false ensures any fallback to notifications/cancelled would be caught
            let transport = TimeoutTestTransport(abandonReturnsTrue: false)
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: Client.Configuration(
                    protocolMode: mode,
                    discoveryTimeout: .seconds(30),
                    connectTimeout: .seconds(3)
                )
            )
            await client.setSleeper(clock.sleeper)

            let connectTask = Task { try await client.connect(transport: transport) }
            #expect(await eventually { await transport.sentData.count == 1 })
            try await clock.waitForWaiters(atLeast: 1)

            clock.advance(by: .seconds(3))
            do {
                _ = try await connectTask.value
                Issue.record("Expected RequestTimeoutError for mode \(mode)")
            } catch let error as RequestTimeoutError {
                #expect(error.method == "connect")
                #expect(error.timeout == .seconds(3))
            }

            #expect(await transport.didDisconnect == true)
            let methods = await transport.sentMessages().compactMap { $0["method"]?.stringValue }
            #expect(methods == [DiscoverServer.name])
            #expect(!methods.contains(CancelledNotification.name))
        }
    }

    @Test("maximumTotalDuration shorter than duration caps deadline even with resetsOnProgress false")
    func maximumTotalDurationShorterThanDurationCapsWithoutProgressReset() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        let handle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 2 })

        let timeout = RequestTimeout(.seconds(10), resetsOnProgress: false, maximumTotalDuration: .seconds(3))
        let waitTask = Task { try await handle.value(timeout: timeout) }
        try await clock.waitForWaiters(atLeast: 1)

        // Advance only 3s (shorter than 10s duration) -> hard cap fires and reports 3s
        clock.advance(by: .seconds(3))
        do {
            _ = try await waitTask.value
            Issue.record("Expected RequestTimeoutError at maximumTotalDuration")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListTools.name)
            #expect(error.requestID == handle.id)
            #expect(error.timeout == .seconds(3))
        }

        await client.disconnect()
    }

    @Test("RequestTimeout(.zero) waits while transport OAuth authorization is active")
    func zeroRequestTimeoutWaitsForActiveOAuthAuthorization() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        await transport.beginAuthorization()
        let handle = try await client.send(ListTools.request())
        #expect(await eventually { await transport.sentData.count == 2 })

        let waitTask = Task { try await handle.value(timeout: RequestTimeout(.zero)) }
        // Timer wakes immediately at .zero and suspends inside transport.authorizationEnd(of:)
        try await transport.waitForAuthorizationCheck()

        // Advance 30s while OAuth sign-in is still in progress: request must remain active
        clock.advance(by: .seconds(30))
        #expect(await client.isRequestActive(id: handle.id) == true)

        // Finish OAuth sign-in: .zero expires immediately afterward
        await transport.finishAuthorization(at: clock.now)
        do {
            _ = try await waitTask.value
            Issue.record("Expected RequestTimeoutError after authorization ends")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListTools.name)
            #expect(error.requestID == handle.id)
            #expect(error.timeout == .zero)
        }

        await client.disconnect()
    }

    @Test("withBatch combined with RequestHandle.value(timeout:) succeeds and times out independently")
    func withBatchCombinedWithRequestHandleValueTimeout() async throws {
        let clock = TestClock()
        let transport = MockTransport()
        let client = Client(name: "test", version: "1.0", configuration: .handshake)
        await client.setSleeper(clock.sleeper)
        try await connectAnsweringInitialize(client, over: transport)

        let (fastHandle, slowHandle) = try await client.withBatch { batch in
            let first = try await batch.add(ListTools.request())
            let second = try await batch.add(ListPrompts.request())
            return (first, second)
        }
        // initialize + initialized + batch array
        try await transport.waitForSentMessages(count: 3)

        let fastWait = Task { try await fastHandle.value(timeout: .seconds(5)) }
        let slowWait = Task { try await slowHandle.value(timeout: .seconds(3)) }
        try await clock.waitForWaiters(atLeast: 2)

        // Answer only the first request in the batch
        try await transport.queue(
            response: ListTools.response(
                id: fastHandle.id,
                result: .init(tools: [Tool(name: "batched", description: "ok", inputSchema: ["type": "object"])])
            )
        )
        let toolsResult = try await fastWait.value
        #expect(toolsResult.tools.map(\.name) == ["batched"])

        // Advance 3s -> second request times out and sends notifications/cancelled for slowHandle.id
        clock.advance(by: .seconds(3))
        do {
            _ = try await slowWait.value
            Issue.record("Expected RequestTimeoutError for slow batched request")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListPrompts.name)
            #expect(error.requestID == slowHandle.id)
            #expect(error.timeout == .seconds(3))
        }

        #expect(
            await eventually {
                let messages = await transport.sentData.compactMap {
                    (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue
                }
                return messages.contains { message in
                    guard message["method"]?.stringValue == CancelledNotification.name,
                        let params = message["params"]?.objectValue
                    else { return false }
                    let cancelledID = try? JSONDecoder().decode(
                        ID.self, from: JSONEncoder().encode(params["requestId"] ?? .null)
                    )
                    return cancelledID == slowHandle.id
                }
            }
        )
        await client.disconnect()
    }

    // MARK: - Exact Authorization Duration Tracking on HTTPClientTransport

    #if swift(>=6.1)
        @Test("HTTPClientTransport without authorizer or custom requestModifier records no authorization state")
        func httpClientTransportNoAuthRecordsNoAuthorization() async throws {
            let clock = TestClock()
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let request = Ping.request()
            let responseBody = try JSONEncoder().encode(Ping.response(id: request.id))
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                let httpResponse = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (httpResponse, responseBody)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false
            )
            await transport.setClock { clock.now }
            try await transport.connect()
            try await transport.send(try JSONEncoder().encode(request))

            #expect(await transport.authorizationEnd(of: request.id) == nil)
            #expect(await transport.authorizationDuration(of: request.id, since: clock.now) == .zero)
            await transport.disconnect()

            // Live ContinuousClock verification (without setClock): real monotonic time
            // advancing across the send must still record no authorization state when
            // neither authorizer nor requestModifier is supplied.
            let (liveConfig, liveKey) = makeIsolatedHTTPConfiguration()
            let liveRequest = Ping.request()
            let liveResponseBody = try JSONEncoder().encode(Ping.response(id: liveRequest.id))
            await IsolatedMockURLProtocol.setHandler(key: liveKey) { _ in
                let httpResponse = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (httpResponse, liveResponseBody)
            }

            let liveTransport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: liveConfig,
                opensStandaloneStream: false
            )
            let beforeSend = ContinuousClock.now
            try await liveTransport.connect()
            try await liveTransport.send(try JSONEncoder().encode(liveRequest))

            #expect(await liveTransport.authorizationEnd(of: liveRequest.id) == nil)
            #expect(await liveTransport.authorizationDuration(of: liveRequest.id, since: beforeSend) == .zero)
            await liveTransport.disconnect()
        }

        @Test("MRTR over HTTPClientTransport without authorizer does not reset deadline on Round 2")
        func mrtrNoAuthDoesNotResetDeadline() async throws {
            for timeout in [
                RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(5)),
                RequestTimeout(.seconds(5), resetsOnProgress: false),
            ] {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let round1Gate = TestAsyncGate()
                defer { Task { await round1Gate.release() } }
                let round2Gate = TestAsyncGate()
                defer { Task { await round2Gate.release() } }
                let seenMethods = TestMethodRecorder()

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)
                    await seenMethods.record(method)

                    let responseData: Data
                    switch method {
                    case DiscoverServer.name:
                        responseData = try JSONEncoder().encode(
                            DiscoverServer.response(
                                id: id,
                                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                            )
                        )
                    case CallTool.name:
                        let callIndex = await seenMethods.count(of: CallTool.name)
                        if callIndex == 1 {
                            await round1Gate.wait()
                            responseData = try JSONEncoder().encode(
                                CallTool.response(
                                    id: id,
                                    result: .inputRequired(
                                        .requests(
                                            [
                                                "confirm": .elicitation(
                                                    message: "Continue?",
                                                    requestedSchema: Elicitation.RequestedSchema(
                                                        properties: ["ok": ["type": "boolean"]]
                                                    )
                                                )
                                            ],
                                            requestState: "round-1"
                                        )
                                    )
                                )
                            )
                        } else {
                            await round2Gate.wait()
                            responseData = try JSONEncoder().encode(
                                CallTool.response(id: id, result: .text("too-late"))
                            )
                        }
                    default:
                        let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (ok, Data())
                    }

                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    capabilities: [.elicitation],
                    configuration: [.stateless(version: Version.v2026_07_28)]
                )
                await client.setSleeper(clock.sleeper)
                await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
                _ = try await client.connect(transport: transport)

                let handle = try await client.startToolCall(name: "wizard")
                let callTask = Task { try await handle.value(timeout: timeout) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: CallTool.name) == 1 })

                // Round 1 spends 3s of server latency, then returns inputRequired -> Round 2 starts
                clock.advance(by: .seconds(3))
                await round1Gate.release()
                #expect(await eventually { await seenMethods.count(of: CallTool.name) == 2 })

                // Advance remaining 2s (total 5s): Round 2 must NOT have reset the anchor!
                clock.advance(by: .seconds(2))
                do {
                    _ = try await callTask.value
                    Issue.record("Expected RequestTimeoutError at 5s total elapsed for \(timeout)")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == CallTool.name)
                    #expect(error.requestID == handle.id)
                    #expect(error.timeout == .seconds(5))
                }

                await round2Gate.release()
                await client.disconnect()
            }
        }

        @Test("connectTimeout over HTTPClientTransport without authorizer bounds discover + initialize fallback")
        func connectTimeoutNoAuthFallbackDoesNotResetDeadline() async throws {
            let clock = TestClock()
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let discoverGate = TestAsyncGate()
            defer { Task { await discoverGate.release() } }
            let initGate = TestAsyncGate()
            defer { Task { await initGate.release() } }
            let seenMethods = TestMethodRecorder()

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = readHTTPRequestBody(request)
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let method = json["method"] as? String ?? ""
                let id = try decodeJSONRPCID(from: json)
                await seenMethods.record(method)

                switch method {
                case DiscoverServer.name:
                    await discoverGate.wait()
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 404,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/plain"]
                    )!
                    return (httpResponse, Data("Not Found".utf8))
                case Initialize.name:
                    await initGate.wait()
                    let responseData = try JSONEncoder().encode(
                        Initialize.response(
                            id: id,
                            result: .init(
                                protocolVersion: Version.v2025_11_25,
                                capabilities: .init(),
                                serverInfo: Implementation(name: "legacy", version: "1.0")
                            )
                        )
                    )
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                default:
                    let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (ok, Data())
                }
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false
            )
            await transport.setClock { clock.now }
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [.automatic, .connectTimeout(.seconds(5))]
            )
            await client.setSleeper(clock.sleeper)

            let connectTask = Task { try await client.connect(transport: transport) }
            try await clock.waitForWaiters(atLeast: 1)
            #expect(await eventually { await seenMethods.count(of: DiscoverServer.name) == 1 })

            // server/discover takes 3s before 404 fallback to initialize
            clock.advance(by: .seconds(3))
            await discoverGate.release()
            #expect(await eventually { await seenMethods.count(of: Initialize.name) == 1 })

            // Remaining 2s elapses during initialize -> must expire at exact 5s total!
            clock.advance(by: .seconds(2))
            do {
                _ = try await connectTask.value
                Issue.record("Expected connect RequestTimeoutError at 5s total")
            } catch let error as RequestTimeoutError {
                #expect(error.method == "connect")
                #expect(error.timeout == .seconds(5))
            }

            await initGate.release()
            await client.disconnect()
        }

        @Test("Cached-token OAuth authorizer on HTTPClientTransport preserves Round 1 and discover server latency")
        func cachedTokenOAuthPreservesEarlierServerLatency() async throws {
            // 1. MRTR with cached-token OAuth authorizer
            do {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let round1Gate = TestAsyncGate()
                defer { Task { await round1Gate.release() } }
                let round2Gate = TestAsyncGate()
                defer { Task { await round2Gate.release() } }
                let seenMethods = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: true)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer cached-token")
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)
                    await seenMethods.record(method)

                    let responseData: Data
                    switch method {
                    case DiscoverServer.name:
                        responseData = try JSONEncoder().encode(
                            DiscoverServer.response(
                                id: id,
                                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                            )
                        )
                    case CallTool.name:
                        if await seenMethods.count(of: CallTool.name) == 1 {
                            await round1Gate.wait()
                            responseData = try JSONEncoder().encode(
                                CallTool.response(
                                    id: id,
                                    result: .inputRequired(
                                        .requests(
                                            [
                                                "confirm": .elicitation(
                                                    message: "Confirm?",
                                                    requestedSchema: Elicitation.RequestedSchema(
                                                        properties: ["ok": ["type": "boolean"]]
                                                    )
                                                )
                                            ],
                                            requestState: "cached-r1"
                                        )
                                    )
                                )
                            )
                        } else {
                            await round2Gate.wait()
                            responseData = try JSONEncoder().encode(
                                CallTool.response(id: id, result: .text("late"))
                            )
                        }
                    default:
                        let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (ok, Data())
                    }

                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    capabilities: [.elicitation],
                    configuration: [.stateless(version: Version.v2026_07_28)]
                )
                await client.setSleeper(clock.sleeper)
                await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
                _ = try await client.connect(transport: transport)

                let handle = try await client.startToolCall(name: "wizard")
                let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(5))
                let callTask = Task { try await handle.value(timeout: timeout) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: CallTool.name) == 1 })

                // Round 1 spends 3s of server latency, then triggers Round 2 (zero-duration cached auth)
                clock.advance(by: .seconds(3))
                await round1Gate.release()
                #expect(await eventually { await seenMethods.count(of: CallTool.name) == 2 })

                // Exact remaining 2s (total 5s) -> maximumTotalDuration MUST fire immediately!
                clock.advance(by: .seconds(2))
                do {
                    _ = try await callTask.value
                    Issue.record("Expected maximumTotalDuration RequestTimeoutError at exact 5s")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == CallTool.name)
                    #expect(error.requestID == handle.id)
                    #expect(error.timeout == .seconds(5))
                }

                await round2Gate.release()
                await client.disconnect()
            }

            // 2. server/discover -> initialize fallback with cached-token OAuth authorizer
            do {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let discoverGate = TestAsyncGate()
                defer { Task { await discoverGate.release() } }
                let initGate = TestAsyncGate()
                defer { Task { await initGate.release() } }
                let seenMethods = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: true)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer cached-token")
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)
                    await seenMethods.record(method)

                    switch method {
                    case DiscoverServer.name:
                        await discoverGate.wait()
                        let responseData = try JSONEncoder().encode(
                            DiscoverServer.response(id: id, error: .methodNotFound("not supported"))
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    case Initialize.name:
                        await initGate.wait()
                        let responseData = try JSONEncoder().encode(
                            Initialize.response(
                                id: id,
                                result: .init(
                                    protocolVersion: Version.v2025_11_25,
                                    capabilities: .init(),
                                    serverInfo: Implementation(name: "legacy", version: "1.0")
                                )
                            )
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    default:
                        let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (ok, Data())
                    }
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    configuration: [.automatic, .connectTimeout(.seconds(5))]
                )
                await client.setSleeper(clock.sleeper)

                let connectTask = Task { try await client.connect(transport: transport) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: DiscoverServer.name) == 1 })

                // server/discover spends 3s, then falls back to initialize (zero-duration cached auth)
                clock.advance(by: .seconds(3))
                await discoverGate.release()
                #expect(await eventually { await seenMethods.count(of: Initialize.name) == 1 })

                // Exact remaining 2s (total 5s) -> connectTimeout MUST fire immediately!
                clock.advance(by: .seconds(2))
                do {
                    _ = try await connectTask.value
                    Issue.record("Expected connect RequestTimeoutError at exact 5s")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == "connect")
                    #expect(error.timeout == .seconds(5))
                }

                await initGate.release()
                await client.disconnect()
            }
        }

        @Test("Interactive slow OAuth sign-in is excluded while Round 1/2 and discover/initialize server latency still counts")
        func slowOAuthExcludedWhileServerLatencyCounts() async throws {
            // 1. MRTR: Round 1 triggers 10s interactive OAuth sign-in (t=0..10s), spends 3s of server latency
            // (t=10..13s), then falls into Round 2 (cached token at t=13s).
            // With maximumTotalDuration = 5s, deadline is exact t=15s (NOT t=5s and NOT t=18s).
            do {
                let clock = TestClock()
                let t0 = clock.now
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let round1Gate = TestAsyncGate()
                defer { Task { await round1Gate.release() } }
                let round2Gate = TestAsyncGate()
                defer { Task { await round2Gate.release() } }
                let challengeGate = TestAsyncGate()
                defer { Task { await challengeGate.release() } }
                let seenAuthorizedCalls = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: false, challengeGate: challengeGate)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)

                    if method == DiscoverServer.name {
                        let responseData = try JSONEncoder().encode(
                            DiscoverServer.response(
                                id: id,
                                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                            )
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    }

                    guard request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token" else {
                        let unauthorized = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["WWW-Authenticate": "Bearer"]
                        )!
                        return (unauthorized, Data())
                    }

                    await seenAuthorizedCalls.record(method)
                    let responseData: Data
                    if await seenAuthorizedCalls.count(of: CallTool.name) == 1 {
                        await round1Gate.wait()
                        responseData = try JSONEncoder().encode(
                            CallTool.response(
                                id: id,
                                result: .inputRequired(
                                    .requests(
                                        [
                                            "confirm": .elicitation(
                                                message: "Proceed?",
                                                requestedSchema: Elicitation.RequestedSchema(
                                                    properties: ["ok": ["type": "boolean"]]
                                                )
                                            )
                                        ],
                                        requestState: "oauth-r1"
                                    )
                                )
                            )
                        )
                    } else {
                        await round2Gate.wait()
                        responseData = try JSONEncoder().encode(
                            CallTool.response(id: id, result: .text("too-late"))
                        )
                    }
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    capabilities: [.elicitation],
                    configuration: [.stateless(version: Version.v2026_07_28)]
                )
                await client.setSleeper(clock.sleeper)
                await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
                _ = try await client.connect(transport: transport)

                let handle = try await client.startToolCall(name: "oauth_wizard")
                let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(5))
                let callTask = Task { try await handle.value(timeout: timeout) }
                try await clock.waitForWaiters(atLeast: 1)

                // Wait for 401 interactive sign-in to start, then simulate exact 10s sign-in
                #expect(await eventually { authorizer.challengeCount == 1 })
                clock.advance(by: .seconds(5))
                #expect(await eventually { await transport.authorizationWaiterCount == 1 })
                clock.advance(by: .seconds(5))
                await challengeGate.release()

                // Sign-in ended at t=10s -> timer re-arms for t=15s
                #expect(await eventually { await seenAuthorizedCalls.count(of: CallTool.name) == 1 })
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await transport.authorizationDuration(of: handle.id, since: t0) == .seconds(10))

                // Round 1 spends 3s of server latency (t=10..13s), then triggers Round 2 (cached token)
                clock.advance(by: .seconds(3))
                await round1Gate.release()
                #expect(await eventually { await seenAuthorizedCalls.count(of: CallTool.name) == 2 })

                // At t=14s (4s of server latency): still active
                clock.advance(by: .seconds(1))
                #expect(await client.isRequestActive(id: handle.id) == true)

                // At t=15s (exact 5s of non-OAuth time): MUST expire!
                clock.advance(by: .seconds(1))
                do {
                    _ = try await callTask.value
                    Issue.record("Expected maximumTotalDuration RequestTimeoutError at exact t=15s")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == CallTool.name)
                    #expect(error.requestID == handle.id)
                    #expect(error.timeout == .seconds(5))
                }

                await round2Gate.release()
                await client.disconnect()
            }

            // 2. connectTimeout: server/discover triggers 10s OAuth sign-in (t=0..10s), spends 3s of server
            // latency (t=10..13s), then falls back to initialize. Deadline is exact t=15s.
            do {
                let clock = TestClock()
                let t0 = clock.now
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let discoverGate = TestAsyncGate()
                defer { Task { await discoverGate.release() } }
                let initGate = TestAsyncGate()
                defer { Task { await initGate.release() } }
                let challengeGate = TestAsyncGate()
                defer { Task { await challengeGate.release() } }
                let seenAuthorized = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: false, challengeGate: challengeGate)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    guard request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token" else {
                        let unauthorized = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["WWW-Authenticate": "Bearer"]
                        )!
                        return (unauthorized, Data())
                    }

                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)
                    await seenAuthorized.record(method)

                    switch method {
                    case DiscoverServer.name:
                        await discoverGate.wait()
                        let responseData = try JSONEncoder().encode(
                            DiscoverServer.response(id: id, error: .methodNotFound("not supported"))
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    case Initialize.name:
                        await initGate.wait()
                        let responseData = try JSONEncoder().encode(
                            Initialize.response(
                                id: id,
                                result: .init(
                                    protocolVersion: Version.v2025_11_25,
                                    capabilities: .init(),
                                    serverInfo: Implementation(name: "legacy", version: "1.0")
                                )
                            )
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    default:
                        let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (ok, Data())
                    }
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    configuration: [.automatic, .connectTimeout(.seconds(5))]
                )
                await client.setSleeper(clock.sleeper)

                let connectTask = Task { try await client.connect(transport: transport) }
                try await clock.waitForWaiters(atLeast: 1)

                // Simulate exact 10s interactive OAuth sign-in
                #expect(await eventually { authorizer.challengeCount == 1 })
                clock.advance(by: .seconds(5))
                #expect(await eventually { await transport.authorizationWaiterCount == 1 })
                clock.advance(by: .seconds(5))
                await challengeGate.release()

                #expect(await eventually { await seenAuthorized.count(of: DiscoverServer.name) == 1 })
                try await clock.waitForWaiters(atLeast: 1)
                let discoverID = try #require(await client.currentConnectRequestDispatches().first?.id)
                #expect(await transport.authorizationDuration(of: discoverID, since: t0) == .seconds(10))

                // server/discover spends 3s (t=10..13s) before returning -32601 -> falls back to initialize
                clock.advance(by: .seconds(3))
                await discoverGate.release()
                #expect(await eventually { await seenAuthorized.count(of: Initialize.name) == 1 })

                // Exact remaining 2s (t=13..15s) -> connectTimeout MUST fire!
                clock.advance(by: .seconds(2))
                do {
                    _ = try await connectTask.value
                    Issue.record("Expected connect RequestTimeoutError at exact t=15s")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == "connect")
                    #expect(error.timeout == .seconds(5))
                }

                await initGate.release()
                await client.disconnect()
            }
        }

        @Test("resetsOnProgress excludes post-progress OAuth on later MRTR round without premature expiry")
        func resetsOnProgressExcludesPostProgressOAuth() async throws {
            let clock = TestClock()
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let token = ProgressToken.string("post-progress-oauth")
            let round1Gate = TestAsyncGate()
            defer { Task { await round1Gate.release() } }
            let round2Gate = TestAsyncGate()
            defer { Task { await round2Gate.release() } }
            let round3Gate = TestAsyncGate()
            defer { Task { await round3Gate.release() } }
            let elicitationGate = TestAsyncGate()
            defer { Task { await elicitationGate.release() } }
            let challengeGate = TestAsyncGate()
            defer { Task { await challengeGate.release() } }
            let seenCalls = TestMethodRecorder()
            let authorizer = MockOAuthAuthorizer(initiallySignedIn: true, challengeGate: challengeGate)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = readHTTPRequestBody(request)
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let method = json["method"] as? String ?? ""
                let id = try decodeJSONRPCID(from: json)

                if method == DiscoverServer.name {
                    let responseData = try JSONEncoder().encode(
                        DiscoverServer.response(
                            id: id,
                            result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                        )
                    )
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                if method == CallTool.name {
                    // Round 3 requires a fresh token after challenge
                    let countBefore = await seenCalls.count(of: CallTool.name)
                    if countBefore >= 2 && request.value(forHTTPHeaderField: "Authorization") != "Bearer signed-in-token" {
                        let unauthorized = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["WWW-Authenticate": "Bearer"]
                        )!
                        return (unauthorized, Data())
                    }

                    await seenCalls.record(method)
                    let callNumber = await seenCalls.count(of: CallTool.name)
                    if callNumber == 1 {
                        await round1Gate.wait()
                        let progress = try JSONEncoder().encode(
                            ProgressNotification.message(.init(progressToken: token, progress: 1, total: 3))
                        )
                        let response = try JSONEncoder().encode(
                            CallTool.response(
                                id: id,
                                result: .inputRequired(
                                    .requests(
                                        [
                                            "step1": .elicitation(
                                                message: "Step 1",
                                                requestedSchema: Elicitation.RequestedSchema(
                                                    properties: ["ok": ["type": "boolean"]]
                                                )
                                            )
                                        ],
                                        requestState: "s1"
                                    )
                                )
                            )
                        )
                        let sse =
                            "data: \(String(decoding: progress, as: UTF8.self))\n\ndata: \(String(decoding: response, as: UTF8.self))\n\n"
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"]
                        )!
                        return (httpResponse, Data(sse.utf8))
                    } else if callNumber == 2 {
                        await round2Gate.wait()
                        let progress = try JSONEncoder().encode(
                            ProgressNotification.message(.init(progressToken: token, progress: 2, total: 3))
                        )
                        let response = try JSONEncoder().encode(
                            CallTool.response(
                                id: id,
                                result: .inputRequired(
                                    .requests(
                                        [
                                            "step2": .elicitation(
                                                message: "Step 2",
                                                requestedSchema: Elicitation.RequestedSchema(
                                                    properties: ["ok": ["type": "boolean"]]
                                                )
                                            )
                                        ],
                                        requestState: "s2"
                                    )
                                )
                            )
                        )
                        let sse =
                            "data: \(String(decoding: progress, as: UTF8.self))\n\ndata: \(String(decoding: response, as: UTF8.self))\n\n"
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"]
                        )!
                        return (httpResponse, Data(sse.utf8))
                    } else {
                        await round3Gate.wait()
                        let responseData = try JSONEncoder().encode(
                            CallTool.response(id: id, result: .text("done"))
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    }
                }

                let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (ok, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                authorizer: authorizer
            )
            await transport.setClock { clock.now }
            let client = Client(
                name: "test",
                version: "1.0",
                capabilities: [.elicitation],
                configuration: [.stateless(version: Version.v2026_07_28)]
            )
            await client.setSleeper(clock.sleeper)
            let elicitationCalls = TestMethodRecorder()
            await client.setElicitationHandler { _, _ in
                await elicitationCalls.record("elicit")
                if await elicitationCalls.count(of: "elicit") == 2 {
                    await elicitationGate.wait()
                }
                return .accept(["ok": .bool(true)])
            }
            _ = try await client.connect(transport: transport)

            let handle = try await client.startToolCall(name: "progress_oauth_wizard", meta: Metadata(progressToken: token))
            let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true)
            let callTask = Task { try await handle.value(timeout: timeout) }
            try await clock.waitForWaiters(atLeast: 1)
            #expect(await eventually { await seenCalls.count(of: CallTool.name) == 1 })

            // t=4s: Round 1 delivers progress (lastProgress = 4s) and transitions to Round 2
            clock.advance(by: .seconds(4))
            await round1Gate.release()
            #expect(await eventually { await seenCalls.count(of: CallTool.name) == 2 })

            // t=5s: timer wakes, sees lastProgress=4s, re-arms for t=9s
            clock.advance(by: .seconds(1))
            try await clock.waitForWaiters(atLeast: 1)

            // t=6s: Round 2 delivers progress (lastProgress = 6s); hold elicitation until t=7s
            clock.advance(by: .seconds(1))
            await round2Gate.release()
            #expect(await eventually { await elicitationCalls.count(of: "elicit") == 2 })

            // t=7s: Round 3 starts and triggers 401 OAuth challenge lasting t=7..17s (10s)
            clock.advance(by: .seconds(1))
            await elicitationGate.release()
            #expect(await eventually { authorizer.challengeCount == 1 })

            // t=9s: timer wakes and waits inside authorizationDuration for Round 3's OAuth
            clock.advance(by: .seconds(2))
            #expect(await eventually { await transport.authorizationWaiterCount == 1 })

            // t=17s: OAuth ends after 10s (t=7..17s) and elicitation #2 took 1s (t=6..7s).
            // Post-progress inactivity anchor is 6s + 1s (elicitation) + 10s (OAuth) = 17s,
            // so deadline MUST be 17s + 5s = 22s (NOT 10s + 5s = 15s, which would prematurely expire at t=17s!).
            clock.advance(by: .seconds(8))
            await challengeGate.release()
            #expect(await eventually { await seenCalls.count(of: CallTool.name) == 3 })
            try await clock.waitForWaiters(atLeast: 1)
            #expect(await client.isRequestActive(id: handle.id) == true)

            // t=21s (4s after OAuth ended, 4s total non-excluded inactivity since progress at t=6s): still active!
            clock.advance(by: .seconds(4))
            #expect(await client.isRequestActive(id: handle.id) == true)

            // t=22s (exact 5s non-excluded inactivity since progress at t=6s): expires!
            clock.advance(by: .seconds(1))
            do {
                _ = try await callTask.value
                Issue.record("Expected inactivity RequestTimeoutError at exact t=22s")
            } catch let error as RequestTimeoutError {
                #expect(error.method == CallTool.name)
                #expect(error.requestID == handle.id)
                #expect(error.timeout == .seconds(5))
            }

            await round3Gate.release()
            await client.disconnect()
        }

        @Test("OAuth completed before RequestHandle.value(timeout:) starts is not credited to the later wait")
        func completedOAuthBeforeWaitDoesNotInflateTimeout() async throws {
            let clock = TestClock()
            let t0 = clock.now
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let responseGate = TestAsyncGate()
            defer { Task { await responseGate.release() } }
            let challengeGate = TestAsyncGate()
            defer { Task { await challengeGate.release() } }
            let seenAuthorized = TestMethodRecorder()
            let authorizer = MockOAuthAuthorizer(initiallySignedIn: false, challengeGate: challengeGate)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = readHTTPRequestBody(request)
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let method = json["method"] as? String ?? ""
                let id = try decodeJSONRPCID(from: json)

                if method == DiscoverServer.name {
                    let responseData = try JSONEncoder().encode(
                        DiscoverServer.response(
                            id: id,
                            result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                        )
                    )
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token" else {
                    let unauthorized = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 401,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["WWW-Authenticate": "Bearer"]
                    )!
                    return (unauthorized, Data())
                }

                await seenAuthorized.record(method)
                await responseGate.wait()
                let responseData = try JSONEncoder().encode(ListTools.response(id: id, result: .init(tools: [])))
                let httpResponse = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (httpResponse, responseData)
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                authorizer: authorizer
            )
            await transport.setClock { clock.now }
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [.stateless(version: Version.v2026_07_28)]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            // Dispatch h1 and h2 concurrently at t=0; both wait on OAuth t=0..10s
            let h1 = try await client.send(ListTools.request())
            let h2 = try await client.send(ListTools.request())
            #expect(await eventually { authorizer.challengeCount == 2 })

            clock.advance(by: .seconds(10))
            await challengeGate.release()
            #expect(await eventually { await seenAuthorized.count(of: ListTools.name) == 2 })
            #expect(await transport.authorizationDuration(of: h2.id, since: t0) == .seconds(10))

            // Advance to t=11s (1s AFTER OAuth ended) before starting h2.value(timeout: .seconds(5))
            clock.advance(by: .seconds(1))
            let t11 = clock.now
            #expect(await transport.authorizationDuration(of: h2.id, since: t11) == .zero)

            let wait2 = Task { try await h2.value(timeout: .seconds(5)) }
            try await clock.waitForWaiters(atLeast: 1)

            // Advancing exactly 5s (t=11..16s) MUST expire h2 (NOT t=26s!)
            clock.advance(by: .seconds(5))
            do {
                _ = try await wait2.value
                Issue.record("Expected h2 RequestTimeoutError at exact t=16s (5s after wait started)")
            } catch let error as RequestTimeoutError {
                #expect(error.method == ListTools.name)
                #expect(error.requestID == h2.id)
                #expect(error.timeout == .seconds(5))
            }

            // Starting RequestTimeout(.zero) on h1 after OAuth already ended MUST expire immediately
            do {
                _ = try await h1.value(timeout: RequestTimeout(.zero))
                Issue.record("Expected h1 RequestTimeout(.zero) to expire immediately after completed OAuth")
            } catch let error as RequestTimeoutError {
                #expect(error.method == ListTools.name)
                #expect(error.requestID == h1.id)
                #expect(error.timeout == .zero)
            }

            await responseGate.release()
            await client.disconnect()
        }

        @Test("TransportWrapper forwards authorizationDuration(of:since:) and respects wrapper overrides")
        func wrappedHTTPClientTransportForwardsAndRespectsOverride() async throws {
            // 1. Nested pass-through TransportWrapper forwards HTTPClientTransport's authorizationDuration(of:since:)
            do {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let round1Gate = TestAsyncGate()
                defer { Task { await round1Gate.release() } }
                let round2Gate = TestAsyncGate()
                defer { Task { await round2Gate.release() } }
                let seenMethods = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: true)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)
                    await seenMethods.record(method)

                    let responseData: Data
                    switch method {
                    case DiscoverServer.name:
                        responseData = try JSONEncoder().encode(
                            DiscoverServer.response(
                                id: id,
                                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                            )
                        )
                    case CallTool.name:
                        if await seenMethods.count(of: CallTool.name) == 1 {
                            await round1Gate.wait()
                            responseData = try JSONEncoder().encode(
                                CallTool.response(
                                    id: id,
                                    result: .inputRequired(
                                        .requests(
                                            [
                                                "confirm": .elicitation(
                                                    message: "Wrapped?",
                                                    requestedSchema: Elicitation.RequestedSchema(
                                                        properties: ["ok": ["type": "boolean"]]
                                                    )
                                                )
                                            ],
                                            requestState: "wrapped-r1"
                                        )
                                    )
                                )
                            )
                        } else {
                            await round2Gate.wait()
                            responseData = try JSONEncoder().encode(
                                CallTool.response(id: id, result: .text("too-late"))
                            )
                        }
                    default:
                        let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (ok, Data())
                    }

                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                let httpTransport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await httpTransport.setClock { clock.now }
                let wrapped: any Transport = PassThroughTransportWrapper(PassThroughTransportWrapper(httpTransport))

                let client = Client(
                    name: "test",
                    version: "1.0",
                    capabilities: [.elicitation],
                    configuration: [.stateless(version: Version.v2026_07_28)]
                )
                await client.setSleeper(clock.sleeper)
                await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
                _ = try await client.connect(transport: wrapped)

                let handle = try await client.startToolCall(name: "wrapped_wizard")
                let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(5))
                let callTask = Task { try await handle.value(timeout: timeout) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: CallTool.name) == 1 })

                clock.advance(by: .seconds(3))
                await round1Gate.release()
                #expect(await eventually { await seenMethods.count(of: CallTool.name) == 2 })

                // Round 2 through nested TransportWrapper must NOT reset maximumTotalDuration to 8s
                clock.advance(by: .seconds(2))
                do {
                    _ = try await callTask.value
                    Issue.record("Expected maximumTotalDuration RequestTimeoutError through nested TransportWrapper")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == CallTool.name)
                    #expect(error.requestID == handle.id)
                    #expect(error.timeout == .seconds(5))
                }

                await round2Gate.release()
                await client.disconnect()
            }

            // 2. A TransportWrapper overriding authorizationDuration(of:since:) is honored (never bypassed)
            do {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let listGate = TestAsyncGate()
                defer { Task { await listGate.release() } }
                let seenMethods = TestMethodRecorder()

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)
                    await seenMethods.record(method)

                    let responseData: Data
                    if method == DiscoverServer.name {
                        responseData = try JSONEncoder().encode(
                            DiscoverServer.response(
                                id: id,
                                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                            )
                        )
                    } else {
                        await listGate.wait()
                        responseData = try JSONEncoder().encode(ListTools.response(id: id, result: .init(tools: [])))
                    }
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                let httpTransport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false
                )
                await httpTransport.setClock { clock.now }
                let wrapper = OverrideDurationTransportWrapper(httpTransport, extraDuration: .seconds(4))

                let client = Client(
                    name: "test",
                    version: "1.0",
                    configuration: [.stateless(version: Version.v2026_07_28)]
                )
                await client.setSleeper(clock.sleeper)
                _ = try await client.connect(transport: wrapper)

                let handle = try await client.send(ListTools.request())
                let waitTask = Task { try await handle.value(timeout: .seconds(5)) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: ListTools.name) == 1 })

                // At t=5s, wrapper override reports 4s of auth duration -> re-arms for t=9s!
                clock.advance(by: .seconds(5))
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await client.isRequestActive(id: handle.id) == true)

                // At t=9s (5s + 4s override): expires!
                clock.advance(by: .seconds(4))
                do {
                    _ = try await waitTask.value
                    Issue.record("Expected RequestTimeoutError at exact t=9s")
                } catch let error as RequestTimeoutError {
                    #expect(error.method == ListTools.name)
                    #expect(error.timeout == .seconds(5))
                }

                await listGate.release()
                await client.disconnect()
            }
        }

        // MARK: - High-Water Mark Prevents Cache Eviction From Moving Deadlines Backwards

        @Test("Evicting completedAuthorizations cache does not snap timeout deadline backwards")
        func completedAuthorizationsEvictionDoesNotSnapDeadlineBackwards() async throws {
            let clock = TestClock()
            let t0 = clock.now
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let token = ProgressToken.string("eviction-progress")
            let round1Gate = TestAsyncGate()
            defer { Task { await round1Gate.release() } }
            let round2Gate = TestAsyncGate()
            defer { Task { await round2Gate.release() } }
            let challengeGate = TestAsyncGate()
            defer { Task { await challengeGate.release() } }
            let seenAuthorizedCalls = TestMethodRecorder()
            let authorizer = MockOAuthAuthorizer(initiallySignedIn: false, challengeGate: challengeGate)

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                let body = readHTTPRequestBody(request)
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let method = json["method"] as? String ?? ""
                let id = try decodeJSONRPCID(from: json)

                if method == DiscoverServer.name {
                    let responseData = try JSONEncoder().encode(
                        DiscoverServer.response(
                            id: id,
                            result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                        )
                    )
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token" else {
                    let unauthorized = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 401,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["WWW-Authenticate": "Bearer"]
                    )!
                    return (unauthorized, Data())
                }

                if method == ListTools.name {
                    let responseData = try JSONEncoder().encode(
                        ListTools.response(id: id, result: .init(tools: []))
                    )
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                if method == CallTool.name {
                    await seenAuthorizedCalls.record(method)
                    if await seenAuthorizedCalls.count(of: CallTool.name) == 1 {
                        await round1Gate.wait()
                        let progress = try JSONEncoder().encode(
                            ProgressNotification.message(.init(progressToken: token, progress: 1, total: 2))
                        )
                        let response = try JSONEncoder().encode(
                            CallTool.response(
                                id: id,
                                result: .inputRequired(
                                    .requests(
                                        [
                                            "confirm": .elicitation(
                                                message: "Proceed?",
                                                requestedSchema: Elicitation.RequestedSchema(
                                                    properties: ["ok": ["type": "boolean"]]
                                                )
                                            )
                                        ],
                                        requestState: "eviction-r1"
                                    )
                                )
                            )
                        )
                        let sse =
                            "data: \(String(decoding: progress, as: UTF8.self))\n\ndata: \(String(decoding: response, as: UTF8.self))\n\n"
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"]
                        )!
                        return (httpResponse, Data(sse.utf8))
                    } else {
                        await round2Gate.wait()
                        let responseData = try JSONEncoder().encode(
                            CallTool.response(id: id, result: .text("completed-after-eviction"))
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    }
                }

                let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (ok, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                authorizer: authorizer
            )
            await transport.setClock { clock.now }
            let client = Client(
                name: "test",
                version: "1.0",
                capabilities: [.elicitation],
                configuration: [.stateless(version: Version.v2026_07_28)]
            )
            await client.setSleeper(clock.sleeper)
            await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
            _ = try await client.connect(transport: transport)

            let handle = try await client.startToolCall(
                name: "eviction_wizard",
                meta: Metadata(progressToken: token)
            )
            let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(10))
            let callTask = Task { try await handle.value(timeout: timeout) }
            try await clock.waitForWaiters(atLeast: 1)

            // Round 1 triggers a 12s interactive OAuth sign-in (t=0..12s).
            // At t=5s, the watchdog wakes and waits for OAuth to complete.
            #expect(await eventually { authorizer.challengeCount == 1 })
            clock.advance(by: .seconds(5))
            #expect(await eventually { await transport.authorizationWaiterCount == 1 })

            // At t=12s, OAuth finishes: watchdog observes 12s auth duration, setting
            // hardDeadline = t0 + 12s + 10s = t0 + 22s and re-arming for t0 + 17s.
            clock.advance(by: .seconds(7))
            await challengeGate.release()
            #expect(await eventually { await seenAuthorizedCalls.count(of: CallTool.name) == 1 })
            try await clock.waitForWaiters(atLeast: 1)
            #expect(await transport.authorizationDuration(of: handle.id, since: t0) == .seconds(12))

            // At t=15s, Round 1 delivers progress (lastProgress = t0 + 15s, pushing
            // inactivityDeadline to t0 + 20s) and inputRequired -> Round 2 starts.
            clock.advance(by: .seconds(3))
            await round1Gate.release()
            #expect(await eventually { await seenAuthorizedCalls.count(of: CallTool.name) == 2 })

            // Issue 65 authorized requests on the same transport to evict Round 1's
            // entry from HTTPClientTransport's 64-entry completedAuthorizations cache.
            for _ in 0..<(HTTPClientTransport.maxCompletedAuthorizations + 1) {
                _ = try await client.listTools()
            }
            #expect(await eventually { await transport.authorizationDuration(of: handle.id, since: t0) == .zero })

            // At t=17s (past the pre-fix backward-snapped hardDeadline of t0 + 10s,
            // but well inside the true hardDeadline of t0 + 22s and inactivityDeadline
            // of t0 + 20s), the watchdog wakes and MUST NOT prematurely expire Round 2.
            clock.advance(by: .seconds(2))
            try await clock.waitForWaiters(atLeast: 1)
            #expect(await client.isRequestActive(id: handle.id) == true)

            // At t=19s (still inside both budgets), Round 2 completes cleanly.
            clock.advance(by: .seconds(2))
            #expect(await client.isRequestActive(id: handle.id) == true)
            await round2Gate.release()

            let result = try await callTask.value
            #expect(result.content == [.text("completed-after-eviction")])

            await client.disconnect()
        }

        @Test("discoveryTimeout restarts full window after authorization ends despite slow pre-401 latency")
        func discoverResultRestartsFullTimeoutAfterAuthorizationEnds() async throws {
            // 1. Pre-401 POST takes 8s on a 10s discoveryTimeout, then OAuth sign-in takes 12s (t=8..20s).
            //    Post-auth response arrives at t=29s (9s after auth ended — well past t=22s where
            //    interval-based exclusion would have expired) -> connects at 2026-07-28 without fallback!
            do {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let pre401Gate = TestAsyncGate()
                defer { Task { await pre401Gate.release() } }
                let postAuthGate = TestAsyncGate()
                defer { Task { await postAuthGate.release() } }
                let challengeGate = TestAsyncGate()
                defer { Task { await challengeGate.release() } }
                let seenMethods = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: false, challengeGate: challengeGate)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)

                    guard request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token" else {
                        await seenMethods.record("unauth-\(method)")
                        await pre401Gate.wait()
                        let unauthorized = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["WWW-Authenticate": "Bearer"]
                        )!
                        return (unauthorized, Data())
                    }

                    await seenMethods.record(method)
                    await postAuthGate.wait()
                    let responseData = try JSONEncoder().encode(
                        DiscoverServer.response(
                            id: id,
                            result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                        )
                    )
                    let httpResponse = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (httpResponse, responseData)
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    configuration: [.automatic, .discoveryTimeout(.seconds(10))]
                )
                await client.setSleeper(clock.sleeper)

                let connectTask = Task { try await client.connect(transport: transport) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: "unauth-\(DiscoverServer.name)") == 1 })

                // Pre-401 POST latency consumes 8s of the initial 10s discoveryTimeout
                clock.advance(by: .seconds(8))
                await pre401Gate.release()
                #expect(await eventually { authorizer.challengeCount == 1 })

                // At t=10s, discovery timer wakes and suspends waiting for authorizationEnd(of:)
                clock.advance(by: .seconds(2))
                #expect(await eventually { await transport.authorizationWaiterCount == 1 })

                // OAuth finishes at t=20s (12s sign-in): full 10s discovery window restarts -> deadline t=30s
                clock.advance(by: .seconds(10))
                await challengeGate.release()
                #expect(await eventually { await seenMethods.count(of: DiscoverServer.name) == 1 })
                try await clock.waitForWaiters(atLeast: 1)

                // At t=29s (9s post-auth; past t=22s), server/discover responds -> succeeds at 2026-07-28!
                clock.advance(by: .seconds(9))
                await postAuthGate.release()
                let info = try await connectTask.value
                #expect(info.protocolVersion == Version.v2026_07_28)
                #expect(await seenMethods.count(of: Initialize.name) == 0)
                await client.disconnect()
            }

            // 2. If server stays silent after auth ends at t=20s, full 10s post-auth expires at exact t=30s
            //    and falls back to initialize.
            do {
                let clock = TestClock()
                let (configuration, key) = makeIsolatedHTTPConfiguration()
                let endpoint = URL(string: "https://example.com/mcp")!
                let pre401Gate = TestAsyncGate()
                defer { Task { await pre401Gate.release() } }
                let postAuthDiscoverGate = TestAsyncGate()
                defer { Task { await postAuthDiscoverGate.release() } }
                let challengeGate = TestAsyncGate()
                defer { Task { await challengeGate.release() } }
                let seenMethods = TestMethodRecorder()
                let authorizer = MockOAuthAuthorizer(initiallySignedIn: false, challengeGate: challengeGate)

                await IsolatedMockURLProtocol.setHandler(key: key) { request in
                    let body = readHTTPRequestBody(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let method = json["method"] as? String ?? ""
                    let id = try decodeJSONRPCID(from: json)

                    guard request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token" else {
                        await seenMethods.record("unauth-\(method)")
                        await pre401Gate.wait()
                        let unauthorized = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["WWW-Authenticate": "Bearer"]
                        )!
                        return (unauthorized, Data())
                    }

                    await seenMethods.record(method)
                    switch method {
                    case DiscoverServer.name:
                        await postAuthDiscoverGate.wait()
                        let responseData = try JSONEncoder().encode(
                            DiscoverServer.response(
                                id: id,
                                result: .init(supportedVersions: [Version.v2026_07_28], capabilities: .init())
                            )
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    case Initialize.name:
                        let responseData = try JSONEncoder().encode(
                            Initialize.response(
                                id: id,
                                result: .init(
                                    protocolVersion: Version.v2025_11_25,
                                    capabilities: .init(),
                                    serverInfo: Implementation(name: "fallback", version: "1.0")
                                )
                            )
                        )
                        let httpResponse = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        return (httpResponse, responseData)
                    default:
                        let ok = HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: "HTTP/1.1", headerFields: nil)!
                        return (ok, Data())
                    }
                }

                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: configuration,
                    opensStandaloneStream: false,
                    authorizer: authorizer
                )
                await transport.setClock { clock.now }
                let client = Client(
                    name: "test",
                    version: "1.0",
                    configuration: [.automatic, .discoveryTimeout(.seconds(10))]
                )
                await client.setSleeper(clock.sleeper)

                let connectTask = Task { try await client.connect(transport: transport) }
                try await clock.waitForWaiters(atLeast: 1)
                #expect(await eventually { await seenMethods.count(of: "unauth-\(DiscoverServer.name)") == 1 })

                clock.advance(by: .seconds(8))
                await pre401Gate.release()
                #expect(await eventually { authorizer.challengeCount == 1 })

                clock.advance(by: .seconds(2))
                #expect(await eventually { await transport.authorizationWaiterCount == 1 })

                clock.advance(by: .seconds(10))
                await challengeGate.release()
                #expect(await eventually { await seenMethods.count(of: DiscoverServer.name) == 1 })
                try await clock.waitForWaiters(atLeast: 1)

                // At t=29s (9s post-auth): still waiting on server/discover, no fallback yet
                clock.advance(by: .seconds(9))
                #expect(await seenMethods.count(of: Initialize.name) == 0)

                // At t=30s (exact 10s post-auth): discovery times out and falls back to initialize!
                clock.advance(by: .seconds(1))
                let info = try await connectTask.value
                #expect(info.protocolVersion == Version.v2025_11_25)
                #expect(await seenMethods.count(of: Initialize.name) == 1)

                await postAuthDiscoverGate.release()
                await client.disconnect()
            }
        }
    #endif

    @Test("Custom Transport using only authorizationEnd(of:) adds per-request delta without erasing Round 1 latency")
    func customTransportAuthorizationEndFallbackPreservesRound1Latency() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        await transport.enablePerIDAuthorization()
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28)]
        )
        await client.setSleeper(clock.sleeper)
        await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
        try await connectStateless(client, over: transport)

        let handle = try await client.startToolCall(name: "custom_transport_wizard")
        #expect(await eventually { await transport.sentData.count == 2 })
        let timeout = RequestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(5))
        let callTask = Task { try await handle.value(timeout: timeout) }
        try await clock.waitForWaiters(atLeast: 1)

        // Round 1 spends 3s of server latency with no OAuth, then triggers Round 2
        clock.advance(by: .seconds(3))
        try await transport.enqueueResponse(
            CallTool.response(
                id: handle.id,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Confirm?",
                                requestedSchema: Elicitation.RequestedSchema(
                                    properties: ["ok": ["type": "boolean"]]
                                )
                            )
                        ],
                        requestState: "custom-r1"
                    )
                )
            )
        )
        #expect(await eventually { await transport.sentData.count == 3 })
        let round2ID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await transport.sentMessages()[2]["id"]))
        )

        // Round 2 reports a fast authorizationEnd 10ms after dispatch (t = 3.01s)
        clock.advance(by: .milliseconds(10))
        await transport.setAuthorizationEnd(clock.now, for: round2ID)

        // Total elapsed 5.01s -> must fire maximumTotalDuration (NOT reset to 8.01s)
        clock.advance(by: .milliseconds(2000))
        do {
            _ = try await callTask.value
            Issue.record("Expected maximumTotalDuration RequestTimeoutError at 5.01s")
        } catch let error as RequestTimeoutError {
            #expect(error.method == CallTool.name)
            #expect(error.requestID == handle.id)
            #expect(error.timeout == .seconds(5))
        }

        await client.disconnect()
    }

    // MARK: - Follow-up Review Regression Tests

    @Test("RequestTimeout.resettingOnProgress creates a capped progress-resetting timeout")
    func requestTimeoutResettingOnProgressFactory() throws {
        let defaultCap = RequestTimeout.resettingOnProgress(.seconds(15))
        #expect(defaultCap.duration == .seconds(15))
        #expect(defaultCap.resetsOnProgress == true)
        #expect(defaultCap.maximumTotalDuration == .seconds(300))
        #expect(defaultCap == RequestTimeout(.seconds(15), resetsOnProgress: true, maximumTotalDuration: .seconds(300)))

        let customCap = RequestTimeout.resettingOnProgress(.seconds(10), maximumTotalDuration: .seconds(60))
        #expect(customCap.duration == .seconds(10))
        #expect(customCap.resetsOnProgress == true)
        #expect(customCap.maximumTotalDuration == .seconds(60))

        let clamped = RequestTimeout.resettingOnProgress(.seconds(-5), maximumTotalDuration: .seconds(-10))
        #expect(clamped.duration == .zero)
        #expect(clamped.resetsOnProgress == true)
        #expect(clamped.maximumTotalDuration == .zero)

        let data = try JSONEncoder().encode(defaultCap)
        #expect(try JSONDecoder().decode(RequestTimeout.self, from: data) == defaultCap)
    }

    @Test("requestTimeout sends notifications/cancelled fallback at 2026-07-28 when abandonRequest returns false")
    func requestTimeoutStatelessFallsBackToCancelledNotification() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: false)
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(3))]
        )
        await client.setSleeper(clock.sleeper)
        try await connectStateless(client, over: transport)

        let listTask = Task { try await client.listTools() }
        #expect(await eventually { await transport.sentData.count == 2 })
        try await clock.waitForWaiters(atLeast: 1)

        clock.advance(by: .seconds(3))

        var timedOutID: ID?
        do {
            _ = try await listTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListTools.name)
            #expect(error.timeout == .seconds(3))
            timedOutID = error.requestID
        }
        let expectedID = try #require(timedOutID)

        #expect(await eventually { await transport.abandonedRequestIDs == [expectedID] })
        #expect(
            await eventually {
                let messages = await transport.sentMessages()
                return messages.contains { message in
                    guard message["method"]?.stringValue == CancelledNotification.name,
                        let params = message["params"]?.objectValue,
                        params["reason"]?.stringValue == "Request timed out"
                    else { return false }
                    let cancelledID = try? JSONDecoder().decode(
                        ID.self, from: JSONEncoder().encode(params["requestId"] ?? .null)
                    )
                    return cancelledID == expectedID
                }
            }
        )

        await client.disconnect()
    }

    @Test("2025-11-25 waitForTaskResult and TaskHandle.result() are excluded from configuration.requestTimeout")
    func waitForTaskResultExcludedFromRequestTimeout() async throws {
        let clock = TestClock()
        let transport = MockTransport()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [.handshake, .tasks, .requestTimeout(.seconds(2))]
        )
        await client.setSleeper(clock.sleeper)
        try await connectAnsweringInitialize(client, over: transport)

        // 1. Direct waitForTaskResult(id:) outlives configuration.requestTimeout without expiring
        let waitTask = Task { try await client.waitForTaskResult(id: "task-v1-direct") }
        // initialize + initialized + tasks/result
        try await transport.waitForSentMessages(count: 3)

        // No timeout watchdog waiter should be registered for tasks/result
        #expect(clock.waiterCount == 0)
        clock.advance(by: .seconds(30))

        let messages1 = await transport.sentData.compactMap {
            (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue
        }
        let directReqID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(messages1.last?["id"]))
        )
        let directPayload = try Value(encoding: CallTool.Result.text("direct-done"))
        try await transport.queue(response: GetTaskPayload.response(id: directReqID, result: directPayload))
        let directResult = try await waitTask.value
        #expect(directResult.content == [.text("direct-done")])

        // 2. TaskHandle.result() at 2025-11-25 entering waitForTaskResult also outlives requestTimeout
        let inputRequiredSnapshot = TaskSnapshot(
            taskID: "task-v1-handle",
            status: .inputRequired,
            createdAt: Date()
        )
        let handle = client.taskHandle(for: inputRequiredSnapshot)
        let handleTask = Task { try await handle.result() }
        try await transport.waitForSentMessages(count: 4)

        #expect(clock.waiterCount == 0)
        clock.advance(by: .seconds(30))

        let messages2 = await transport.sentData.compactMap {
            (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue
        }
        let handleReqID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(messages2.last?["id"]))
        )
        let handlePayload = try Value(encoding: CallTool.Result.text("handle-done"))
        try await transport.queue(response: GetTaskPayload.response(id: handleReqID, result: handlePayload))
        let handleResult = try await handleTask.value
        #expect(handleResult.content == [.text("handle-done")])

        // 3. Meanwhile, getTask(id:) remains bounded by configuration.requestTimeout
        let getTask = Task { try await client.getTask(id: "task-v1-slow-get") }
        try await transport.waitForSentMessages(count: 5)
        try await clock.waitForWaiters(atLeast: 1)
        clock.advance(by: .seconds(2))
        do {
            _ = try await getTask.value
            Issue.record("Expected getTask to time out under configuration.requestTimeout")
        } catch let error as RequestTimeoutError {
            #expect(error.method == GetTask.name)
            #expect(error.timeout == .seconds(2))
        }

        await client.disconnect()
    }

    @Test("disconnect() cleanly resumes timeout watchdogs suspended on local input handlers")
    func disconnectResumesLocalInputWaitersCleanly() async throws {
        let clock = TestClock()
        let transport = TimeoutTestTransport(abandonReturnsTrue: true)
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [.stateless(version: Version.v2026_07_28), .requestTimeout(.seconds(2))]
        )
        await client.setSleeper(clock.sleeper)

        let handlerStarted = Flag()
        let elicitationGate = TestAsyncGate()
        defer { Task { await elicitationGate.release() } }
        await client.setElicitationHandler { _, _ in
            await handlerStarted.set()
            await elicitationGate.wait()
            return .decline
        }
        try await connectStateless(client, over: transport)

        let callTask = Task { try await client.callTool(name: "deploy") }
        #expect(await eventually { await transport.sentData.count == 2 })
        try await clock.waitForWaiters(atLeast: 1)

        let callID = try JSONDecoder().decode(
            ID.self, from: JSONEncoder().encode(try #require(await transport.sentMessages()[1]["id"]))
        )
        try await transport.enqueueResponse(
            CallTool.response(
                id: callID,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Proceed?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "disconnect-r1"
                    )
                )
            )
        )
        #expect(await eventually { await handlerStarted.isSet })

        // Expire initial deadline so watchdog parks in localInputDuration
        clock.advance(by: .seconds(2))
        #expect(await eventually { await client.localInputWaiterCount == 1 })

        // disconnect() must resume local input waiters and end callTask promptly without hanging
        await client.disconnect()
        #expect(await client.localInputWaiterCount == 0)
        await #expect(throws: (any Error).self) {
            _ = try await callTask.value
        }
    }

    @Test("resetsOnProgress refreshes hardAnchor after post-progress OAuth instead of prematurely expiring")
    func resetsOnProgressRefreshesHardAnchorAfterPostProgressOAuth() async throws {
        actor PostProgressOAuthTransport: Transport {
            nonisolated let logger = Logger(label: "mcp.test.post-progress-oauth")
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private var isConnected = false
            private(set) var sentCallIDs: [ID] = []
            private let round1SentSignal = TestSignal()
            private let round2SentSignal = TestSignal()
            private let authBlockedSignal = TestSignal()
            private let authGate = TestSignal()
            private let initialAnchor: ContinuousClock.Instant
            private var initialHardAuthCheckedRound2 = false
            private var round2AuthInterval: (start: ContinuousClock.Instant, end: ContinuousClock.Instant)?

            init(initialAnchor: ContinuousClock.Instant) {
                self.initialAnchor = initialAnchor
                var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
                self.stream = AsyncThrowingStream { continuation = $0 }
                self.continuation = continuation
            }

            func connect() async throws { isConnected = true }

            func disconnect() async {
                isConnected = false
                authGate.signal()
                continuation.finish()
            }

            func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                guard isConnected else { throw MCPError.notConnected }
                let obj = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
                guard let method = obj["method"]?.stringValue, let rawID = obj["id"] else { return }
                let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))
                if method == DiscoverServer.name {
                    let reply = DiscoverServer.response(
                        id: id,
                        result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.tools])
                    )
                    continuation.yield(try JSONEncoder().encode(reply))
                } else if method == CallTool.name {
                    sentCallIDs.append(id)
                    if sentCallIDs.count == 1 {
                        round1SentSignal.signal()
                    } else if sentCallIDs.count == 2 {
                        round2SentSignal.signal()
                    }
                }
            }

            func enqueueResponse<M: MCP.Method>(_ response: Response<M>) throws {
                continuation.yield(try JSONEncoder().encode(response))
            }

            func enqueueNotification<N: MCP.Notification>(_ notification: Message<N>) throws {
                continuation.yield(try JSONEncoder().encode(notification))
            }

            func waitForRound1Sent() async throws {
                try await round1SentSignal.wait(description: "round 1 sent")
            }

            func waitForRound2Sent() async throws {
                try await round2SentSignal.wait(description: "round 2 sent")
            }

            func waitForAuthBlocked() async throws {
                try await authBlockedSignal.wait(description: "post-progress OAuth block")
            }

            func finishRound2OAuth(start: ContinuousClock.Instant, end: ContinuousClock.Instant) {
                round2AuthInterval = (start, end)
                authGate.signal()
            }

            func abandonRequest(_ id: ID) async -> Bool { true }

            func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
                // Round 1 has no OAuth.
                guard let round1ID = sentCallIDs.first, id != round1ID else {
                    return .zero
                }
                if let interval = round2AuthInterval {
                    guard interval.end > start else { return .zero }
                    let clamped = max(interval.start, start)
                    return interval.end > clamped ? (interval.end - clamped) : .zero
                }
                // First hardAuth check (since == t0) arrives before Round 2 enters OAuth.
                if start <= initialAnchor && !initialHardAuthCheckedRound2 {
                    initialHardAuthCheckedRound2 = true
                    return .zero
                }
                // Post-progress authSinceProgress check (since == t2) blocks on Round 2 OAuth (t=12..24s).
                authBlockedSignal.signal()
                try? await authGate.wait(description: "round 2 OAuth completion")
                guard let interval = round2AuthInterval, interval.end > start else { return .zero }
                let clamped = max(interval.start, start)
                return interval.end > clamped ? (interval.end - clamped) : .zero
            }
        }

        let clock = TestClock()
        let t0 = clock.now
        let transport = PostProgressOAuthTransport(initialAnchor: t0)
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .requestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(10)),
            ]
        )
        await client.setSleeper(clock.sleeper)

        let elicitationStarted = TestSignal()
        let elicitationGate = TestSignal()
        defer { elicitationGate.signal() }
        await client.setElicitationHandler { _, _ in
            elicitationStarted.signal()
            try? await elicitationGate.wait(description: "elicitation completion")
            return .accept(["ok": .bool(true)])
        }

        let progress1Received = TestSignal()
        let progress2Received = TestSignal()
        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            if message.params.progress == 1 {
                progress1Received.signal()
            } else if message.params.progress == 2 {
                progress2Received.signal()
            }
        }

        _ = try await client.connect(transport: transport)

        let token = ProgressToken.string("hard-anchor-refresh")
        let callTask = Task {
            try await client.callTool(name: "deploy", meta: Metadata(progressToken: token))
        }
        try await transport.waitForRound1Sent()
        try await clock.waitForWaiters(atLeast: 1)

        // t=2s: progress arrives, then Round 1 requests elicitation (runs t=2..12s).
        clock.advance(by: .seconds(2))
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 1, total: 2))
        )
        try await progress1Received.wait(description: "progress 1")

        let round1ID = try #require(await transport.sentCallIDs.first)
        try await transport.enqueueResponse(
            CallTool.response(
                id: round1ID,
                result: .inputRequired(
                    .requests(
                        [
                            "confirm": .elicitation(
                                message: "Proceed?",
                                requestedSchema: Elicitation.RequestedSchema(properties: ["ok": ["type": "boolean"]])
                            )
                        ],
                        requestState: "r1"
                    )
                )
            )
        )
        try await elicitationStarted.wait(description: "elicitation start")

        // t=5s: watchdog wakes and parks on localInputDuration while elicitation is active.
        clock.advance(by: .seconds(3))
        #expect(await eventually { await client.localInputWaiterCount == 1 })

        // t=12s: elicitation finishes (10s duration), Round 2 dispatches and hits OAuth (t=12..24s).
        clock.advance(by: .seconds(7))
        let t12 = clock.now
        elicitationGate.signal()
        try await transport.waitForRound2Sent()
        try await transport.waitForAuthBlocked()

        // t=24s: Round 2 OAuth finishes (12s duration).
        // True hardAnchor is t0 + 10s (elicitation) + 12s (OAuth) = t22 -> true hardDeadline is t32.
        // Inactivity anchor is t2 + 10s + 12s = t24 -> inactivityDeadline is t29.
        // Without refreshing hardAnchor after post-progress OAuth, stale hardDeadline (t20) would
        // prematurely expire the request at t=24s.
        clock.advance(by: .seconds(12))
        let t24 = clock.now
        await transport.finishRound2OAuth(start: t12, end: t24)

        // Watchdog must re-arm for t=29s instead of expiring at t=24s.
        try await clock.waitForWaiters(atLeast: 1)
        #expect(clock.waiterCount == 1)

        // t=28s: second progress notification pushes inactivityDeadline to t=33s,
        // exposing the true hardDeadline at t=32s.
        clock.advance(by: .seconds(4))
        try await transport.enqueueNotification(
            ProgressNotification.message(.init(progressToken: token, progress: 2, total: 2))
        )
        try await progress2Received.wait(description: "progress 2")

        // t=29s: watchdog wakes, sees progress at t=28s, clamps next deadline to true hardDeadline t=32s.
        clock.advance(by: .seconds(1))
        try await clock.waitForWaiters(atLeast: 1)

        // t=31s: still alive 1s before the true hardDeadline.
        clock.advance(by: .seconds(2))
        #expect(clock.waiterCount == 1)

        // t=32s: expires at the true hardDeadline with maximumTotalDuration (10s).
        clock.advance(by: .seconds(1))
        do {
            _ = try await callTask.value
            Issue.record("Expected RequestTimeoutError at true hardDeadline t=32s")
        } catch let error as RequestTimeoutError {
            #expect(error.method == CallTool.name)
            #expect(error.timeout == .seconds(10))
        }

        await client.disconnect()
    }

    @Test("Extreme and negative Duration values clamp safely without trapping")
    func extremeDurationsDoNotTrap() async throws {
        let now = ContinuousClock.now
        #expect(AsyncSleeper.clamp(.seconds(-5)) == .zero)
        #expect(AsyncSleeper.clamp(.seconds(Int64.max)) == AsyncSleeper.maxSleepDuration)
        #expect(AsyncSleeper.clampedAdd(.seconds(-5), .seconds(3)) == .seconds(3))
        #expect(AsyncSleeper.clampedAdd(.seconds(-5), .seconds(-2)) == .zero)
        #expect(AsyncSleeper.advance(now, by: .seconds(Int64.max)) == now + AsyncSleeper.maxSleepDuration)
        #expect(AsyncSleeper.clampedAdd(.seconds(Int64.max), .seconds(Int64.max)) == AsyncSleeper.maxSleepDuration)
        let computed = Client.clampedDeadline(
            hardAnchor: now,
            inactivityAnchor: now,
            inactivity: .seconds(Int64.max),
            maximumTotal: .seconds(Int64.max)
        )
        #expect(computed.deadline == now + AsyncSleeper.maxSleepDuration)

        let value = try await Client.withTimeout(.seconds(Int64.max)) {
            return 42
        }
        #expect(value == 42)

        // Verify AsyncSleeper.live.sleepFor and sleepUntil handle raw extreme durations/deadlines
        // without trapping (synchronised with TestSignal, no fixed wall-clock sleeps).
        let sleepForStarted = TestSignal()
        let sleepForTask = Task {
            sleepForStarted.signal()
            try await AsyncSleeper.live.sleepFor(.seconds(Int64.max))
        }
        try await sleepForStarted.wait(description: "live sleepFor started")
        sleepForTask.cancel()
        do {
            try await sleepForTask.value
            Issue.record("Expected CancellationError from cancelled live sleepFor")
        } catch is CancellationError {}

        let sleepUntilStarted = TestSignal()
        let overflowingDeadline = ContinuousClock.now + .seconds(Int64.max)
        let sleepUntilTask = Task {
            sleepUntilStarted.signal()
            try await AsyncSleeper.live.sleepUntil(overflowingDeadline)
        }
        try await sleepUntilStarted.wait(description: "live sleepUntil started")
        sleepUntilTask.cancel()
        do {
            try await sleepUntilTask.value
            Issue.record("Expected CancellationError from cancelled live sleepUntil")
        } catch is CancellationError {}

        // Overflowing Retry-After header with extreme maximumDelay clamps safely.
        let extremePolicy = RetryPolicy(
            maximumAttempts: 2,
            maximumDelay: .seconds(Int64.max),
            usesJitter: false,
            respectsRetryAfter: true
        )
        let delay = extremePolicy.delay(
            forFailedAttempt: 1,
            error: HTTPStatusError(statusCode: 429, headers: ["Retry-After": "999999999999999999999999999999"])
        )
        #expect(delay == AsyncSleeper.maxSleepDuration)

        // End-to-end: custom Transport returning extreme and negative authorizationDuration across MRTR rounds
        // saturates without trapping inside Client.awaitResult.
        actor ExtremeAuthTransport: Transport {
            nonisolated let logger = Logger(label: "mcp.test.extreme-auth")
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private var isConnected = false
            private(set) var callIDs: [ID] = []
            private let round1Sent = TestSignal()
            private let round2Sent = TestSignal()
            private let authChecked = TestSignal()

            init() {
                var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
                self.stream = AsyncThrowingStream { continuation = $0 }
                self.continuation = continuation
            }

            func connect() async throws { isConnected = true }
            func disconnect() async {
                isConnected = false
                continuation.finish()
            }
            func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                guard isConnected else { throw MCPError.notConnected }
                let obj = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
                guard let method = obj["method"]?.stringValue, let rawID = obj["id"] else { return }
                let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))
                if method == DiscoverServer.name {
                    let reply = DiscoverServer.response(
                        id: id,
                        result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.tools])
                    )
                    continuation.yield(try JSONEncoder().encode(reply))
                } else if method == CallTool.name {
                    callIDs.append(id)
                    if callIDs.count == 1 { round1Sent.signal() }
                    if callIDs.count == 2 { round2Sent.signal() }
                }
            }

            func enqueueResponse<M: MCP.Method>(_ response: Response<M>) throws {
                continuation.yield(try JSONEncoder().encode(response))
            }

            func waitForRound1Sent() async throws { try await round1Sent.wait(description: "round 1 sent") }
            func waitForRound2Sent() async throws { try await round2Sent.wait(description: "round 2 sent") }
            func waitForAuthChecked() async throws { try await authChecked.wait(description: "auth checked") }

            func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
                authChecked.signal()
                if id == callIDs.first {
                    return .seconds(Int64.max)
                }
                return .seconds(-10)
            }
        }

        let clock = TestClock()
        let transport = ExtremeAuthTransport()
        let client = Client(
            name: "test",
            version: "1.0",
            capabilities: [.elicitation],
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .requestTimeout(.seconds(5), resetsOnProgress: false, maximumTotalDuration: .seconds(10)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        await client.setElicitationHandler { _, _ in .accept(["ok": .bool(true)]) }
        _ = try await client.connect(transport: transport)

        let callTask = Task { try await client.callTool(name: "extreme-auth-op") }
        try await transport.waitForRound1Sent()
        try await clock.waitForWaiters(atLeast: 1)

        let round1ID = try #require(await transport.callIDs.first)
        try await transport.enqueueResponse(
            CallTool.response(
                id: round1ID,
                result: .inputRequired(
                    .requests(
                        ["confirm": .elicitation(message: "Go?", requestedSchema: .init(properties: ["ok": ["type": "boolean"]]))],
                        requestState: "r1"
                    )
                )
            )
        )
        try await transport.waitForRound2Sent()

        // Wake the watchdog at t=5s so it queries authorizationDuration across both dispatches
        // (.seconds(Int64.max) + .seconds(-10)) and re-arms without overflowing.
        clock.advance(by: .seconds(5))
        try await transport.waitForAuthChecked()
        try await clock.waitForWaiters(atLeast: 1)

        let round2ID = try #require(await transport.callIDs.last)
        try await transport.enqueueResponse(
            CallTool.response(id: round2ID, result: .init(content: [.text("clamped-ok")]))
        )
        let result = try await callTask.value
        #expect(result.content == [.text("clamped-ok")])
        await client.disconnect()
    }

    @Test("Hard-cap refresh observing new OAuth preserves post-progress inactivity offset and re-checks progress")
    func hardCapRefreshPreservesPostProgressOffsetAndRechecksProgress() async throws {
        // Scenario A: OAuth starts during hard-cap refresh after post-progress check; post-progress offset must not drop.
        do {
            actor HardCapRefreshTransport: Transport {
                nonisolated let logger = Logger(label: "mcp.test.hard-cap-refresh")
                private let stream: AsyncThrowingStream<Data, Swift.Error>
                private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
                private var isConnected = false
                private(set) var callID: ID?
                private let callSentSignal = TestSignal()
                private let hardRefreshBlockedSignal = TestSignal()
                private let authGate = TestSignal()
                private let initialAnchor: ContinuousClock.Instant
                private var hardCheckCount = 0
                private var authInterval: (start: ContinuousClock.Instant, end: ContinuousClock.Instant)?

                init(initialAnchor: ContinuousClock.Instant) {
                    self.initialAnchor = initialAnchor
                    var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
                    self.stream = AsyncThrowingStream { continuation = $0 }
                    self.continuation = continuation
                }

                func connect() async throws { isConnected = true }
                func disconnect() async {
                    isConnected = false
                    authGate.signal()
                    continuation.finish()
                }
                func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }

                func send(_ data: Data, options: TransportSendOptions) async throws {
                    guard isConnected else { throw MCPError.notConnected }
                    let obj = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
                    guard let method = obj["method"]?.stringValue, let rawID = obj["id"] else { return }
                    let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))
                    if method == DiscoverServer.name {
                        let reply = DiscoverServer.response(
                            id: id,
                            result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.tools])
                        )
                        continuation.yield(try JSONEncoder().encode(reply))
                    } else if method == CallTool.name {
                        callID = id
                        callSentSignal.signal()
                    }
                }

                func enqueueResponse<M: MCP.Method>(_ response: Response<M>) throws {
                    continuation.yield(try JSONEncoder().encode(response))
                }

                func enqueueNotification<N: MCP.Notification>(_ notification: Message<N>) throws {
                    continuation.yield(try JSONEncoder().encode(notification))
                }

                func waitForCallSent() async throws {
                    try await callSentSignal.wait(description: "call sent")
                }

                func waitForHardRefreshBlocked() async throws {
                    try await hardRefreshBlockedSignal.wait(description: "hard-cap refresh OAuth block")
                }

                func finishOAuth(start: ContinuousClock.Instant, end: ContinuousClock.Instant) {
                    authInterval = (start, end)
                    authGate.signal()
                }

                func abandonRequest(_ id: ID) async -> Bool { true }

                func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
                    if let interval = authInterval {
                        guard interval.end > start else { return .zero }
                        let clamped = max(interval.start, start)
                        return interval.end > clamped ? (interval.end - clamped) : .zero
                    }
                    if start <= initialAnchor {
                        hardCheckCount += 1
                        if hardCheckCount == 1 {
                            return .zero
                        }
                        // Second since: initialAnchor call is the hard-cap refresh after post-progress checks!
                        hardRefreshBlockedSignal.signal()
                        try? await authGate.wait(description: "hard-cap refresh OAuth")
                        guard let interval = authInterval, interval.end > start else { return .zero }
                        let clamped = max(interval.start, start)
                        return interval.end > clamped ? (interval.end - clamped) : .zero
                    }
                    // Initial post-progress check sees no OAuth yet.
                    return .zero
                }
            }

            let clock = TestClock()
            let t0 = clock.now
            let transport = HardCapRefreshTransport(initialAnchor: t0)
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .requestTimeout(.seconds(10), resetsOnProgress: true, maximumTotalDuration: .seconds(20)),
                ]
            )
            await client.setSleeper(clock.sleeper)

            let progressReceived = TestSignal()
            await client.addNotificationHandler(for: ProgressNotification.self) { _ in
                progressReceived.signal()
            }

            _ = try await client.connect(transport: transport)

            let token = ProgressToken.string("hard-refresh-offset")
            let callTask = Task {
                try await client.callTool(name: "long-op", meta: Metadata(progressToken: token))
            }
            try await transport.waitForCallSent()
            try await clock.waitForWaiters(atLeast: 1)

            // t=8s: progress arrives.
            clock.advance(by: .seconds(8))
            try await transport.enqueueNotification(
                ProgressNotification.message(.init(progressToken: token, progress: 1, total: 2))
            )
            try await progressReceived.wait(description: "progress 1")

            // t=10s: initial deadline wakes watchdog; hard-cap refresh hits OAuth running t=10..24s (14s).
            clock.advance(by: .seconds(2))
            let t10 = clock.now
            try await transport.waitForHardRefreshBlocked()

            // t=24s: OAuth finishes. True inactivityAnchor = t8 + 14s = t22 -> deadline t32.
            // Without recomputing post-progress auth, stale inactivityAnchor = max(t14, t8+0) = t14 -> premature expiry at t24!
            clock.advance(by: .seconds(14))
            let t24 = clock.now
            await transport.finishOAuth(start: t10, end: t24)

            try await clock.waitForWaiters(atLeast: 1)
            #expect(clock.waiterCount == 1)

            // t=31s: still alive (1s before true inactivityDeadline t=32s); response arrives and succeeds.
            clock.advance(by: .seconds(7))
            let callID = try #require(await transport.callID)
            try await transport.enqueueResponse(
                CallTool.response(id: callID, result: .init(content: [.text("preserved")]))
            )
            let result = try await callTask.value
            #expect(result.content == [.text("preserved")])
            await client.disconnect()
        }

        // Scenario B: Progress arrives while watchdog is suspended in post-progress auth (after lastProgress read).
        // Scenario C: Progress arriving while suspended at/after maximumTotalDuration cannot bypass the hard cap.
        actor PostProgressBlockingAuthTransport: Transport {
            nonisolated let logger = Logger(label: "mcp.test.progress-during-post-auth")
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private var isConnected = false
            private(set) var callID: ID?
            private let initialAnchor: ContinuousClock.Instant
            private let callSentSignal = TestSignal()
            private let authBlockedSignal = TestSignal()
            private let authGate = TestSignal()
            private var shouldBlockPostProgressAuth = false
            private var didBlockOnce = false
            private(set) var recordedAuthSince: [ContinuousClock.Instant] = []

            init(initialAnchor: ContinuousClock.Instant) {
                self.initialAnchor = initialAnchor
                var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
                self.stream = AsyncThrowingStream { continuation = $0 }
                self.continuation = continuation
            }

            func connect() async throws { isConnected = true }
            func disconnect() async {
                isConnected = false
                authGate.signal()
                continuation.finish()
            }
            func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                guard isConnected else { throw MCPError.notConnected }
                let obj = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
                guard let method = obj["method"]?.stringValue, let rawID = obj["id"] else { return }
                let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))
                if method == DiscoverServer.name {
                    let reply = DiscoverServer.response(
                        id: id,
                        result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.tools])
                    )
                    continuation.yield(try JSONEncoder().encode(reply))
                } else if method == CallTool.name {
                    callID = id
                    callSentSignal.signal()
                }
            }

            func enqueueResponse<M: MCP.Method>(_ response: Response<M>) throws {
                continuation.yield(try JSONEncoder().encode(response))
            }

            func enqueueNotification<N: MCP.Notification>(_ notification: Message<N>) throws {
                continuation.yield(try JSONEncoder().encode(notification))
            }

            func waitForCallSent() async throws {
                try await callSentSignal.wait(description: "call sent")
            }

            func enableBlockOnPostProgressAuth() {
                shouldBlockPostProgressAuth = true
            }

            func waitForAuthBlocked() async throws {
                try await authBlockedSignal.wait(description: "post-progress auth check blocked")
            }

            func releaseAuth() {
                authGate.signal()
            }

            func abandonRequest(_ id: ID) async -> Bool { true }

            func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
                recordedAuthSince.append(start)
                // Only block on the post-progress authSinceProgress call (start > initialAnchor),
                // after the initial lastProgress(for:) check has already recorded observedProgressFloor.
                if shouldBlockPostProgressAuth && !didBlockOnce && start > initialAnchor {
                    didBlockOnce = true
                    authBlockedSignal.signal()
                    try? await authGate.wait(description: "post-progress auth gate")
                }
                return .zero
            }
        }

        // Scenario B: Post-await progress re-check extends inactivity deadline when hard cap has not elapsed.
        do {
            let clock = TestClock()
            let t0 = clock.now
            let transport = PostProgressBlockingAuthTransport(initialAnchor: t0)
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .requestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(20)),
                ]
            )
            await client.setSleeper(clock.sleeper)

            let progress1Received = TestSignal()
            let progress2Received = TestSignal()
            await client.addNotificationHandler(for: ProgressNotification.self) { message in
                if message.params.progress == 1 {
                    progress1Received.signal()
                } else if message.params.progress == 2 {
                    progress2Received.signal()
                }
            }

            _ = try await client.connect(transport: transport)

            let token = ProgressToken.string("progress-during-post-await")
            let callTask = Task {
                try await client.callTool(name: "op", meta: Metadata(progressToken: token))
            }
            try await transport.waitForCallSent()
            try await clock.waitForWaiters(atLeast: 1)

            // t=2s: initial progress establishes observedProgressFloor = t2.
            clock.advance(by: .seconds(2))
            try await transport.enqueueNotification(
                ProgressNotification.message(.init(progressToken: token, progress: 1, total: 2))
            )
            try await progress1Received.wait(description: "progress 1")

            // t=5s: watchdog wakes, reads lastProgress = t2, and re-arms for t=7s.
            clock.advance(by: .seconds(3))
            try await clock.waitForWaiters(atLeast: 1)

            // Block inside post-progress authSinceProgress (start == t2 > initialAnchor) at t=7s.
            await transport.enableBlockOnPostProgressAuth()
            clock.advance(by: .seconds(2))
            try await transport.waitForAuthBlocked()

            // While suspended in authSinceProgress (after lastProgress(for:) already ran), progress 2 arrives at t=7s.
            try await transport.enqueueNotification(
                ProgressNotification.message(.init(progressToken: token, progress: 2, total: 2))
            )
            try await progress2Received.wait(description: "progress 2 during post-progress auth")
            await transport.releaseAuth()

            // Post-await progress re-check must detect t7 != t2 and re-arm for t=12s instead of expiring at t=7s!
            try await clock.waitForWaiters(atLeast: 1)
            #expect(clock.waiterCount == 1)

            let callID = try #require(await transport.callID)
            try await transport.enqueueResponse(
                CallTool.response(id: callID, result: .init(content: [.text("alive")]))
            )
            let result = try await callTask.value
            #expect(result.content == [.text("alive")])
            await client.disconnect()
        }

        // Scenario C: Progress arriving while suspended at maximumTotalDuration must not livelock or bypass the hard cap.
        do {
            let clock = TestClock()
            let t0 = clock.now
            let transport = PostProgressBlockingAuthTransport(initialAnchor: t0)
            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .stateless(version: Version.v2026_07_28),
                    .requestTimeout(.seconds(5), resetsOnProgress: true, maximumTotalDuration: .seconds(10)),
                ]
            )
            await client.setSleeper(clock.sleeper)

            let progress1Received = TestSignal()
            let progress2Received = TestSignal()
            let progress3Received = TestSignal()
            await client.addNotificationHandler(for: ProgressNotification.self) { message in
                if message.params.progress == 1 {
                    progress1Received.signal()
                } else if message.params.progress == 2 {
                    progress2Received.signal()
                } else if message.params.progress == 3 {
                    progress3Received.signal()
                }
            }

            _ = try await client.connect(transport: transport)

            let token = ProgressToken.string("hard-cap-no-livelock")
            let callTask = Task {
                try await client.callTool(name: "streaming-op", meta: Metadata(progressToken: token))
            }
            try await transport.waitForCallSent()
            try await clock.waitForWaiters(atLeast: 1)

            // t=4s: progress 1; t=5s: watchdog re-arms for t=9s.
            clock.advance(by: .seconds(4))
            try await transport.enqueueNotification(
                ProgressNotification.message(.init(progressToken: token, progress: 1, total: 3))
            )
            try await progress1Received.wait(description: "progress 1")
            clock.advance(by: .seconds(1))
            try await clock.waitForWaiters(atLeast: 1)

            // t=8s: progress 2; t=9s: watchdog clamps next deadline to hard cap t=10s.
            clock.advance(by: .seconds(3))
            try await transport.enqueueNotification(
                ProgressNotification.message(.init(progressToken: token, progress: 2, total: 3))
            )
            try await progress2Received.wait(description: "progress 2")
            clock.advance(by: .seconds(1))
            try await clock.waitForWaiters(atLeast: 1)

            // t=10s: hard cap reached; block inside post-progress auth and deliver progress 3 while blocked.
            await transport.enableBlockOnPostProgressAuth()
            clock.advance(by: .seconds(1))
            let t10 = clock.now
            try await transport.waitForAuthBlocked()

            try await transport.enqueueNotification(
                ProgressNotification.message(.init(progressToken: token, progress: 3, total: 3))
            )
            try await progress3Received.wait(description: "progress 3 at hard cap")
            await transport.releaseAuth()

            // Hard cap has elapsed -> must expire immediately with maximumTotalDuration (10s),
            // without running a redundant re-check pass for progress 3 (since: t10).
            do {
                _ = try await callTask.value
                Issue.record("Expected RequestTimeoutError at maximumTotalDuration t=10s")
            } catch let error as RequestTimeoutError {
                #expect(error.method == CallTool.name)
                #expect(error.timeout == .seconds(10))
            }
            #expect(await !transport.recordedAuthSince.contains(t10))

            await client.disconnect()
        }
    }

    @Test("abandonRequest runs in an uncancelled task on 2026-07-28 timeout without spurious notifications/cancelled")
    func abandonRequestRunsUncancelledOnStatelessTimeout() async throws {
        actor CancellationCheckingTransport: Transport {
            nonisolated let logger = Logger(label: "mcp.test.abandon-uncancelled")
            private let stream: AsyncThrowingStream<Data, Swift.Error>
            private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
            private var isConnected = false
            private(set) var sentMethods: [String] = []
            private(set) var abandonSawCancellation: Bool?
            private let listToolsSentSignal = TestSignal()
            private let allowAbandonCheckSignal = TestSignal()
            private let abandonFinishedSignal = TestSignal()

            init() {
                var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
                self.stream = AsyncThrowingStream { continuation = $0 }
                self.continuation = continuation
            }

            func connect() async throws { isConnected = true }
            func disconnect() async {
                isConnected = false
                allowAbandonCheckSignal.signal()
                continuation.finish()
            }
            func receive() async -> AsyncThrowingStream<Data, Swift.Error> { stream }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                guard isConnected else { throw MCPError.notConnected }
                let obj = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
                guard let method = obj["method"]?.stringValue else { return }
                sentMethods.append(method)
                if method == DiscoverServer.name, let rawID = obj["id"] {
                    let id = try JSONDecoder().decode(ID.self, from: JSONEncoder().encode(rawID))
                    let reply = DiscoverServer.response(
                        id: id,
                        result: .init(supportedVersions: [Version.v2026_07_28], capabilities: [.tools])
                    )
                    continuation.yield(try JSONEncoder().encode(reply))
                } else if method == ListTools.name {
                    listToolsSentSignal.signal()
                }
            }

            func waitForListToolsSent() async throws {
                try await listToolsSentSignal.wait(description: "tools/list sent")
            }

            func allowAbandonCheck() {
                allowAbandonCheckSignal.signal()
            }

            func abandonRequest(_ id: ID) async -> Bool {
                // Wait until the caller's awaitResult has returned and run defer { timer.cancel() }.
                try? await allowAbandonCheckSignal.wait(description: "allow abandon cancellation check")
                let cancelled = Task.isCancelled
                abandonSawCancellation = cancelled
                abandonFinishedSignal.signal()
                return !cancelled
            }

            func waitForAbandonFinished() async throws {
                try await abandonFinishedSignal.wait(description: "abandonRequest finished")
            }
        }

        let clock = TestClock()
        let transport = CancellationCheckingTransport()
        let client = Client(
            name: "test",
            version: "1.0",
            configuration: [
                .stateless(version: Version.v2026_07_28),
                .requestTimeout(.seconds(2)),
            ]
        )
        await client.setSleeper(clock.sleeper)
        _ = try await client.connect(transport: transport)

        let callTask = Task { try await client.listTools() }
        try await transport.waitForListToolsSent()
        try await clock.waitForWaiters(atLeast: 1)

        clock.advance(by: .seconds(2))

        do {
            _ = try await callTask.value
            Issue.record("Expected RequestTimeoutError")
        } catch let error as RequestTimeoutError {
            #expect(error.method == ListTools.name)
            #expect(error.timeout == .seconds(2))
        }

        // Now that callTask.value has exited (so defer { timer.cancel() } has definitely run),
        // release abandonRequest to observe whether its task inherited watchdog cancellation,
        // and wait for sendTimeoutCancellation to finish before inspecting sentMethods.
        await transport.allowAbandonCheck()
        try await transport.waitForAbandonFinished()
        #expect(await eventually { await client.inFlightTimeoutCancellationCount == 0 })
        #expect(await transport.abandonSawCancellation == false)
        #expect(await !transport.sentMethods.contains(CancelledNotification.name))
        await client.disconnect()
    }

    #if swift(>=6.1)
        @Test("POST SSE stream resumption OAuth sign-in is excluded from requestTimeout")
        func postSSEResumptionOAuthIsExcludedFromRequestTimeout() async throws {
            let clock = TestClock()
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let challengeGate = TestAsyncGate()
            defer { Task { await challengeGate.release() } }
            let authorizer = MockOAuthAuthorizer(initiallySignedIn: true, challengeGate: challengeGate)
            let callToolID = Mutex<ID?>(nil)
            let getAttempts = AttemptCounter()

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    let attempt = getAttempts.next()
                    let lastEventID = request.value(forHTTPHeaderField: HTTPHeaderName.lastEventID)
                    #expect(lastEventID == "evt-resume-1")
                    if attempt == 1 {
                        let response = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 401,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["WWW-Authenticate": "Bearer"]
                        )!
                        return (response, Data())
                    }
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer signed-in-token")
                    let id = try #require(callToolID.withLock { $0 })
                    let payload = try JSONEncoder().encode(
                        CallTool.response(id: id, result: .init(content: [.text("resumed-after-oauth")]))
                    )
                    let sse = "id: evt-resume-2\ndata: \(String(decoding: payload, as: UTF8.self))\n\n"
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    return (response, Data(sse.utf8))
                }

                let body = readHTTPRequestBody(request)
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let method = json["method"] as? String ?? ""
                let id = try decodeJSONRPCID(from: json)

                if method == Initialize.name {
                    let reply = try JSONEncoder().encode(
                        Initialize.response(
                            id: id,
                            result: .init(
                                protocolVersion: Version.v2025_11_25,
                                capabilities: .init(tools: .init()),
                                serverInfo: .init(name: "test-server", version: "1.0")
                            )
                        )
                    )
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "application/json",
                            HTTPHeaderName.sessionID: "sess-resume-oauth",
                        ]
                    )!
                    return (response, reply)
                }

                if method == InitializedNotification.name {
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 202,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (response, Data())
                }

                if method == CallTool.name {
                    callToolID.withLock { $0 = id }
                    // Prime SSE stream with an event ID and retry interval, then close before sending response.
                    let sse = "id: evt-resume-1\nretry: 1\ndata:\n\n"
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    return (response, Data(sse.utf8))
                }

                let response = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 202,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (response, Data())
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                authorizer: authorizer
            )
            await transport.setClock { clock.now }

            let client = Client(
                name: "test",
                version: "1.0",
                configuration: [
                    .handshake,
                    .requestTimeout(.seconds(5)),
                ]
            )
            await client.setSleeper(clock.sleeper)
            _ = try await client.connect(transport: transport)

            let callTask = Task { try await client.callTool(name: "resumable") }
            try await clock.waitForWaiters(atLeast: 1)
            #expect(await eventually { authorizer.challengeCount == 1 })

            // Advance 5s to trigger the timeout watchdog while resumption GET OAuth sign-in is in flight.
            clock.advance(by: .seconds(5))
            #expect(await eventually { await transport.authorizationWaiterCount == 1 })

            // Advance another 15s (total 20s, far beyond 5s requestTimeout) while user signs in.
            clock.advance(by: .seconds(15))
            await challengeGate.release()

            let result = try await callTask.value
            #expect(result.content == [.text("resumed-after-oauth")])
            await client.disconnect()
        }

        @Test("Disconnecting during POST SSE resumption sleep sends no GET and leaves authorization state empty")
        func disconnectDuringSSEResumptionSleepSendsNoGETAndClearsAuth() async throws {
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let postDelivered = TestSignal()
            let getCount = AttemptCounter()
            let modifierCalls = AttemptCounter()

            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                if request.httpMethod == "GET" {
                    _ = getCount.next()
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    return (response, Data())
                }

                let sse = "id: evt-sleep-1\nretry: 5000\ndata:\n\n"
                postDelivered.signal()
                let response = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (response, Data(sse.utf8))
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                requestModifier: { _ in
                    _ = modifierCalls.next()
                }
            )
            try await transport.connect()

            let request = CallTool.request(.init(name: "slow-resume"))
            let sendTask = Task {
                try await transport.send(try JSONEncoder().encode(request))
            }
            try await postDelivered.wait(description: "POST SSE stream delivered")

            // Disconnect while resumeResponseStream is sleeping in its 5s retry delay.
            await transport.disconnect()
            _ = try? await sendTask.value

            #expect(getCount.next() == 1)  // zero GET requests sent
            #expect(modifierCalls.next() == 2)  // modifier ran only once for initial POST
            #expect(await transport.authorizationEnd(of: request.id) == nil)
            #expect(await transport.authorizationDuration(of: request.id, since: ContinuousClock.now) == .zero)
        }

        @Test("HTTPClientTransport caps stored authorization intervals while continuing to track active waits and lastEnded")
        func httpClientTransportCapsIntervalsWhilePreservingActiveWaitAndLastEnded() async throws {
            let clock = TestClock()
            let (configuration, key) = makeIsolatedHTTPConfiguration()
            let endpoint = URL(string: "https://example.com/mcp")!
            let request = CallTool.request(.init(name: "long-polling-op"))
            let finalResponsePayload = try JSONEncoder().encode(
                CallTool.response(id: request.id, result: .init(content: [.text("done-after-cap")]))
            )
            let totalPollingResumptions = HTTPClientTransport.maxAuthorizationIntervalsPerRequest + 3
            let getCount = AttemptCounter()
            let blockedModifierEntered = TestSignal()
            let blockedModifierGate = TestAsyncGate()
            defer { Task { await blockedModifierGate.release() } }
            let modifierStep = AttemptCounter()

            await IsolatedMockURLProtocol.setHandler(key: key) { httpRequest in
                // Advance clock between HTTP round-trips so consecutive resumption intervals are non-adjacent.
                clock.advance(by: .milliseconds(500))
                if httpRequest.httpMethod == "GET" {
                    let count = getCount.next()
                    if count <= totalPollingResumptions {
                        // Deliver a new progress event with a fresh ID so resumeResponseStream resets attempts = 0.
                        let notification = try JSONEncoder().encode(
                            ProgressNotification.message(
                                .init(progressToken: .string("poll"), progress: Double(count), total: Double(totalPollingResumptions + 1))
                            )
                        )
                        let sse = "id: evt-poll-\(count)\nretry: 10\ndata: \(String(decoding: notification, as: UTF8.self))\n\n"
                        let response = HTTPURLResponse(
                            url: endpoint,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"]
                        )!
                        return (response, Data(sse.utf8))
                    }
                    let sse = "id: evt-poll-final\ndata: \(String(decoding: finalResponsePayload, as: UTF8.self))\n\n"
                    let response = HTTPURLResponse(
                        url: endpoint,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    return (response, Data(sse.utf8))
                }

                let sse = "id: evt-poll-0\nretry: 10\ndata:\n\n"
                let response = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (response, Data(sse.utf8))
            }

            let transport = HTTPClientTransport(
                endpoint: endpoint,
                configuration: configuration,
                opensStandaloneStream: false,
                requestModifier: { _ in
                    let step = modifierStep.next()
                    // Advance by 1s between calls so each interval is non-adjacent and distinct.
                    clock.advance(by: .seconds(1))
                    if step == totalPollingResumptions + 2 {
                        // Beyond the 32-interval cap: park here to prove waitForActiveAuthorization still waits!
                        blockedModifierEntered.signal()
                        await blockedModifierGate.wait()
                    }
                }
            )
            await transport.setClock { clock.now }
            try await transport.connect()

            let sendTask = Task {
                try await transport.send(try JSONEncoder().encode(request))
            }

            // Wait until the post-cap requestModifier is actively running.
            try await blockedModifierEntered.wait(description: "post-cap modifier entered")

            // Even after exceeding the 32-interval cap, authorizationEnd(of:) must wait for the active call.
            let authEndTask = Task { await transport.authorizationEnd(of: request.id) }
            #expect(await eventually { await transport.authorizationWaiterCount == 1 })

            clock.advance(by: .seconds(5))
            let expectedLastEnded = clock.now
            await blockedModifierGate.release()

            let observedEnd = await authEndTask.value
            try await sendTask.value

            #expect(observedEnd == expectedLastEnded)
            #expect(await transport.authorizationIntervalCount(for: request.id) == HTTPClientTransport.maxAuthorizationIntervalsPerRequest)
            await transport.disconnect()
        }
    #endif
}

#if swift(>=6.1)
    func makeIsolatedHTTPConfiguration() -> (configuration: URLSessionConfiguration, key: String) {
        let key = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = HTTPClientTransport.defaultMaximumConnectionsPerHost
        config.protocolClasses = [IsolatedMockURLProtocol.self]
        config.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
        return (config, key)
    }

    func readHTTPRequestBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    func decodeJSONRPCID(from json: [String: Any]) throws -> ID {
        guard let rawID = json["id"] else {
            return .number(0)
        }
        let encoded = try JSONSerialization.data(withJSONObject: ["id": rawID])
        struct Envelope: Decodable { let id: ID }
        return try JSONDecoder().decode(Envelope.self, from: encoded).id
    }

    private actor TestAsyncGate {
        private var released = false
        private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

        func wait() async {
            guard !released, !Task.isCancelled else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if released || Task.isCancelled {
                        continuation.resume()
                    } else {
                        waiters.append((id, continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        private func cancelWaiter(_ id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            waiters.remove(at: index).continuation.resume()
        }

        func release() {
            guard !released else { return }
            released = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.continuation.resume()
            }
        }
    }

    private actor TestMethodRecorder {
        private var counts: [String: Int] = [:]

        func record(_ method: String) {
            counts[method, default: 0] += 1
        }

        func count(of method: String) -> Int {
            counts[method, default: 0]
        }
    }

    private actor PassThroughTransportWrapper: TransportWrapper {
        nonisolated let wrapped: any Transport
        init(_ wrapped: any Transport) { self.wrapped = wrapped }
    }

    private actor OverrideDurationTransportWrapper: TransportWrapper {
        nonisolated let wrapped: any Transport
        private let extraDuration: Duration

        init(_ wrapped: any Transport, extraDuration: Duration) {
            self.wrapped = wrapped
            self.extraDuration = extraDuration
        }

        func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
            let base = await wrapped.authorizationDuration(of: id, since: start) ?? .zero
            return base + extraDuration
        }
    }

    private final class MockOAuthAuthorizer: HTTPClientAuthorizer {
        private struct State {
            var token: String?
            var challengeCount = 0
        }

        private let state: Mutex<State>
        private let challengeGate: TestAsyncGate?

        init(initiallySignedIn: Bool, challengeGate: TestAsyncGate? = nil) {
            self.state = Mutex(State(token: initiallySignedIn ? "cached-token" : nil))
            self.challengeGate = challengeGate
        }

        var challengeCount: Int {
            state.withLock { $0.challengeCount }
        }

        var maximumAuthorizationAttempts: Int { 2 }

        func prepare(for endpoint: URL, session: URLSession) async throws {}

        func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
            guard let token = state.withLock({ $0.token }) else { return [:] }
            return ["Authorization": "Bearer \(token)"]
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            guard let challengeGate else { return .unhandled }
            state.withLock { $0.challengeCount += 1 }
            await challengeGate.wait()
            state.withLock { $0.token = "signed-in-token" }
            return .retry
        }
    }
#endif

private extension Client {
    /// Runs `cancelTask()` synchronously on the `Client` actor immediately before
    /// `expirePendingRequest`, deterministically reproducing the race where
    /// off-actor task cancellation resolves `ResponseSlot` before `cancelCancelledTask`
    /// runs and `expirePendingRequest` enters the actor first.
    func triggerCancelThenExpireRace(
        id: ID,
        method: String,
        cancelTask: () -> Void,
        didTimeout: TimeoutState
    ) async {
        cancelTask()
        await expirePendingRequest(
            id: id,
            method: method,
            timeout: .seconds(2),
            cancelsOnTimeout: true,
            didTimeout: didTimeout
        )
    }
}
