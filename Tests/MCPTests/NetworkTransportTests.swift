import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(Network)
    import Network

    /// A mock implementation of NetworkConnectionProtocol for testing
    final class MockNetworkConnection: NetworkConnectionProtocol, @unchecked Sendable {
        private let lock = NSLock()

        /// Current state of the connection
        private var mockState: NWConnection.State = .setup

        /// Error to be returned on send/receive operations
        private var mockError: Swift.Error?

        /// Data queue for testing
        private var dataToReceive: [Received] = []
        private var sentData: [Data] = []

        /// One completion of a receive: bytes, the context they belong to, and whether they
        /// complete it.
        private struct Received {
            var data: Data
            var context: NWConnection.ContentContext
            var isComplete: Bool
        }

        /// The context of a TCP stream: one for the whole connection, final, so its completion
        /// is the peer's FIN.
        static let streamContext = NWConnection.ContentContext(identifier: "stream", isFinal: true)

        /// The number of times `receive` was called
        private var receives = 0

        /// Whether the peer closed the connection: once the queued data is read, a receive
        /// reports the close, and the last queued stream chunk completes the stream context.
        private var peerClosed = false

        /// Send completions held until `completeHeldSends(error:)`, while `holdsSendCompletions`
        private var holdsSendCompletions = false
        private var heldSendCompletions: [@Sendable (NWError?) -> Void] = []

        /// Receive completions held until `cancel()`, while `holdsReceiveCompletions`
        private var holdsReceiveCompletions = false
        private var heldReceiveCompletions:
            [@Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void] = []

        /// The state update handler
        public var stateUpdateHandler: ((@Sendable (NWConnection.State) -> Void))? {
            get { lock.withLock { _stateUpdateHandler } }
            set { lock.withLock { _stateUpdateHandler = newValue } }
        }
        private var _stateUpdateHandler: ((@Sendable (NWConnection.State) -> Void))?

        /// Current state
        var state: NWConnection.State {
            lock.withLock { mockState }
        }

        /// The mock has no path, like a connection that was never started.
        var currentPath: NWPath? { nil }

        /// The states `start()` moves through, in order, when the connection is neither cancelled
        /// nor failed. Default `.ready`; a `.waiting` state simulates a peer the connection
        /// can't reach yet, and a `.failed` one a refused connection.
        private let startStates: [NWConnection.State]

        /// Whether `cancel()` leaves `state` and the handler alone. The real NWConnection reports
        /// `.cancelled` later, on its queue, not inside `cancel()`.
        private let defersCancellation: Bool

        /// Whether `cancel()` has been called
        private var cancelRequested = false

        /// Initialize a mock connection that moves to `startState` when started
        init(startState: NWConnection.State = .ready, defersCancellation: Bool = false) {
            self.startStates = [startState]
            self.defersCancellation = defersCancellation
        }

        /// Initialize a mock connection that moves through `startStates` when started
        init(startStates: [NWConnection.State], defersCancellation: Bool = false) {
            self.startStates = startStates
            self.defersCancellation = defersCancellation
        }

        /// Start the connection
        func start(queue: DispatchQueue) {
            let (cancelled, error, state) = lock.withLock {
                (cancelRequested || mockState == .cancelled, mockError, mockState)
            }
            // A cancelled connection cannot be restarted; the real NWConnection reports no further
            // state, so neither does the mock. A retry must use a fresh connection instead.
            guard !cancelled else { return }
            if error != nil {
                updateState(state)
            } else {
                for state in startStates { updateState(state) }
            }
        }

        /// Send data through the connection
        func send(
            content: Data?,
            contentContext: NWConnection.ContentContext,
            isComplete: Bool,
            completion: NWConnection.SendCompletion
        ) {
            let (error, holds) = lock.withLock {
                if let content = content { sentData.append(content) }
                return (mockError, holdsSendCompletions)
            }

            switch completion {
            case .contentProcessed(let handler):
                if holds {
                    lock.withLock { heldSendCompletions.append(handler) }
                    return
                }
                handler(error as? NWError)
            default:
                break
            }
        }

        /// Receive data from the connection
        func receive(
            minimumIncompleteLength: Int,
            maximumLength: Int,
            completion: @escaping @Sendable (
                Data?, NWConnection.ContentContext?, Bool, NWError?
            ) -> Void
        ) {
            let (state, error, received, closed, held):
                (NWConnection.State, Swift.Error?, Received?, Bool, Bool) = lock.withLock {
                    receives += 1
                    let cancelledByHeldMode = cancelRequested && holdsReceiveCompletions
                    guard !cancelledByHeldMode, mockState != .cancelled, mockError == nil else {
                        return (cancelledByHeldMode ? .cancelled : mockState, mockError, nil, false, false)
                    }
                    guard !dataToReceive.isEmpty else {
                        if !peerClosed && holdsReceiveCompletions {
                            heldReceiveCompletions.append(completion)
                            return (mockState, nil, nil, false, true)
                        }
                        return (mockState, nil, nil, peerClosed, false)
                    }
                    var received = dataToReceive.removeFirst()
                    if peerClosed && dataToReceive.isEmpty && received.context === Self.streamContext {
                        received.isComplete = true
                    }
                    return (mockState, nil, received, false, false)
                }

            if held { return }
            if state == .cancelled {
                completion(nil, nil, true, NWError.posix(POSIXErrorCode.ECANCELED))
                return
            }
            if let error {
                completion(nil, nil, false, error as? NWError)
                return
            }
            if closed {
                // A graceful close with no more bytes: the stream context completes.
                completion(nil, Self.streamContext, true, nil)
                return
            }
            if let received {
                completion(received.data, received.context, received.isComplete, nil)
            } else {
                completion(Data(), nil, false, nil)
            }
        }

        /// Holds idle `receive` completions until `cancel()` resumes them with `ECANCELED`.
        func holdReceivesUntilCancelled() {
            lock.withLock { holdsReceiveCompletions = true }
        }

        /// Number of currently suspended `receive` completions waiting for `cancel()`.
        var pendingReceiveCount: Int {
            lock.withLock { heldReceiveCompletions.count }
        }

        /// The number of times `receive` was called
        var receiveCount: Int {
            lock.withLock { receives }
        }

        /// Cancel the connection
        func cancel() {
            let heldReceives = lock.withLock {
                () -> [@Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void] in
                cancelRequested = true
                let pending = heldReceiveCompletions
                heldReceiveCompletions.removeAll()
                return pending
            }
            for completion in heldReceives {
                completion(nil, nil, true, NWError.posix(POSIXErrorCode.ECANCELED))
            }
            guard !defersCancellation else { return }
            updateState(.cancelled)
        }

        /// Whether `cancel()` has been called, whether or not `.cancelled` was delivered
        var isCancelRequested: Bool {
            lock.withLock { cancelRequested }
        }

        // Test helpers

        /// Simulate the connection becoming ready
        func simulateReady() {
            updateState(.ready)
        }

        /// Simulate the connection becoming preparing
        func simulatePreparing() {
            updateState(.preparing)
        }

        /// Simulate the connection waiting for a usable path with `error`
        func simulateWaiting(_ error: NWError) {
            updateState(.waiting(error))
        }

        /// Simulate a connection failure
        func simulateFailure(error: Swift.Error? = nil) {
            let nwError = (error as? NWError) ?? NWError.posix(POSIXErrorCode(rawValue: 57)!)
            let newState = NWConnection.State.failed(nwError)
            // Set `mockError` and `mockState` under one lock so `readMessages()` cannot
            // observe `mockError`, call `cancel()`, and have `updateState` overwrite `.cancelled`.
            let (handler, heldReceives) = lock.withLock {
                () -> (
                    (@Sendable (NWConnection.State) -> Void)?,
                    [@Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void]
                ) in
                mockError = error
                let pending = heldReceiveCompletions
                heldReceiveCompletions.removeAll()
                guard mockState != .cancelled else { return (nil, pending) }
                mockState = newState
                return (_stateUpdateHandler, pending)
            }
            for completion in heldReceives {
                completion(nil, nil, false, nwError)
            }
            handler?(newState)
        }

        /// Simulate a graceful close by the peer, after the data already queued
        func simulatePeerClose() {
            lock.withLock { peerClosed = true }
        }

        /// Simulate connection cancellation
        func simulateCancellation() {
            updateState(.cancelled)
        }

        /// Update the connection state and notify handler
        private func updateState(_ newState: NWConnection.State) {
            // Snapshot handler outside the lock to avoid holding the lock during callback
            let handler = lock.withLock { () -> (@Sendable (NWConnection.State) -> Void)? in
                mockState = newState
                return _stateUpdateHandler
            }
            handler?(newState)
        }

        /// Queue a chunk of the TCP stream to be received
        func queueDataForReceiving(_ data: Data) {
            lock.withLock {
                dataToReceive.append(Received(data: data, context: Self.streamContext, isComplete: false))
            }
        }

        /// Queue a whole message of a message protocol, such as a UDP datagram or a WebSocket
        /// message: it arrives in one read that completes `context`.
        func queueMessage(_ data: Data, context: NWConnection.ContentContext) {
            lock.withLock {
                dataToReceive.append(Received(data: data, context: context, isComplete: true))
            }
        }

        /// Queue a heartbeat, as a 0.12 peer sends it, to be received
        func queueHeartbeat() {
            queueDataForReceiving(NetworkTransport.Heartbeat().data)
        }

        /// Queue text message to be received
        func queueTextMessage(_ text: String) {
            guard let data = text.data(using: .utf8) else { return }
            queueDataForReceiving(data)
        }

        /// Get all sent data
        func getSentData() -> [Data] {
            lock.withLock { sentData }
        }

        /// Clear sent data buffer
        func clearSentData() {
            lock.withLock { sentData.removeAll() }
        }

        /// Hold the completions of later sends until `completeHeldSends(error:)`
        func holdSendCompletions() {
            lock.withLock { holdsSendCompletions = true }
        }

        /// The number of send completions held
        var heldSendCount: Int {
            lock.withLock { heldSendCompletions.count }
        }

        /// Call the held send completions with `error`
        func completeHeldSends(error: NWError?) {
            let handlers = lock.withLock {
                defer { heldSendCompletions.removeAll() }
                return heldSendCompletions
            }
            for handler in handlers { handler(error) }
        }
    }

    /// Records the connections a `NetworkTransport` factory vends, so a test can assert that a
    /// retry built a fresh connection rather than restarting the cancelled one.
    // @unchecked Sendable: every access to `connections` goes through `lock`.
    final class MadeConnections: @unchecked Sendable {
        private let lock = NSLock()
        private var connections: [MockNetworkConnection] = []
        func add(_ connection: MockNetworkConnection) { lock.withLock { connections.append(connection) } }
        var count: Int { lock.withLock { connections.count } }
        var latest: MockNetworkConnection? { lock.withLock { connections.last } }
        var all: [MockNetworkConnection] { lock.withLock { connections } }
    }

    @Suite("Network Transport Tests", .serialized)
    struct NetworkTransportTests {
        @Test("Heartbeat Creation And Parsing")
        func testHeartbeatCreationAndParsing() {
            // 656 seconds after 2001 is 656,000 ms (0x0A0280), little-endian after the magic bytes.
            let heartbeat = NetworkTransport.Heartbeat(timestamp: Date(timeIntervalSinceReferenceDate: 656))
            let data = heartbeat.data

            #expect(data.count == NetworkTransport.Heartbeat.encodedLength)
            #expect(data.count == 12)
            #expect(Array(data.prefix(4)) == Array("\u{1F493}".utf8))
            #expect(Array(data.dropFirst(4)) == [0x80, 0x02, 0x0A, 0, 0, 0, 0, 0])
            #expect(NetworkTransport.Heartbeat.isAtStart(of: data))
            #expect(!NetworkTransport.Heartbeat.isAtStart(of: Data([0x01, 0x02, 0x03])))
        }

        @Test("Reconnection Configuration")
        func testReconnectionConfiguration() async {
            // Create custom config
            let config = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true,
                maximumAttempts: 3,
                multiplier: 2.0
            )

            #expect(config.isEnabled == true)
            #expect(config.maximumAttempts == 3)
            #expect(config.multiplier == 2.0)

            // Test backoff delay calculation
            let firstDelay = config.backoffDelay(forAttempt: 1)
            let secondDelay = config.backoffDelay(forAttempt: 2)
            let thirdDelay = config.backoffDelay(forAttempt: 3)

            #expect(firstDelay == .milliseconds(500))
            #expect(secondDelay == .seconds(1))
            #expect(thirdDelay == .seconds(2))

            // Test disabled config
            let disabledConfig = NetworkTransport.ReconnectionConfiguration.disabled
            #expect(disabledConfig.isEnabled == false)

            // `.enabled` is not the transport's default, which is `.disabled`.
            #expect(NetworkTransport.ReconnectionConfiguration.enabled.isEnabled)
            #expect(NetworkTransport.ReconnectionConfiguration.enabled.maximumAttempts == 5)

            // The public initializer's defaults
            let transport = NetworkTransport(
                connection: NWConnection(host: "127.0.0.1", port: 9, using: .tcp))
            #expect(await transport.reconnection == .disabled)
            #expect(await transport.connectTimeout == .seconds(30))
            #expect(await transport.maximumMessageLength == 16 << 20)
            #expect(await transport.maximumMessageLength == NetworkTransport.maxMessageLength)
        }

        @Test("Reconnection configuration clamps mutations and caps custom backoff")
        func reconnectionValueClamps() {
            var config = NetworkTransport.ReconnectionConfiguration(maximumAttempts: 0,
                initialDelay: .seconds(-1), maximumDelay: .seconds(-2), multiplier: .nan)
            #expect(config.maximumAttempts == 1 && config.initialDelay == .zero)
            #expect(config.maximumDelay == .zero && config.multiplier == 1)
            config.maximumAttempts = -1
            config.initialDelay = .seconds(2)
            #expect(config.initialDelay == .seconds(2) && config.maximumDelay == .zero)
            config.maximumDelay = .seconds(-1)
            #expect(config.maximumDelay == .zero)
            // An initial delay above the cap waits only the cap.
            config.maximumDelay = .seconds(1)
            #expect(config.backoffDelay(forAttempt: 1) == .seconds(1))
            #expect(config.backoffDelay(forAttempt: 2) == .seconds(1))
            config.multiplier = .infinity
            #expect(config.maximumAttempts == 1 && config.multiplier == 1)
            config.initialDelay = .seconds(-1)
            #expect(config.initialDelay == .zero)
            config = .init(initialDelay: .milliseconds(20), maximumDelay: .milliseconds(50), multiplier: 2)
            #expect(config.backoffDelay(forAttempt: 1) == .milliseconds(20))
            #expect(config.backoffDelay(forAttempt: 2) == .milliseconds(40))
            #expect(config.backoffDelay(forAttempt: 3) == .milliseconds(50))
            #expect(config.backoffDelay(forAttempt: Int.max) == .milliseconds(50))
            #expect(config.backoffDelay(forAttempt: Int.min) == .milliseconds(20))
        }

        @Test("Reconnection delays clamp independently, so mutation order does not matter")
        func reconnectionDelayOrder() {
            var maximumFirst = NetworkTransport.ReconnectionConfiguration.enabled
            maximumFirst.maximumDelay = .milliseconds(100)
            maximumFirst.initialDelay = .milliseconds(50)
            var initialFirst = NetworkTransport.ReconnectionConfiguration.enabled
            initialFirst.initialDelay = .milliseconds(50)
            initialFirst.maximumDelay = .milliseconds(100)
            #expect(maximumFirst == initialFirst)
            #expect(maximumFirst.initialDelay == .milliseconds(50))
            #expect(maximumFirst.maximumDelay == .milliseconds(100))

            // Raising the initial delay for a while leaves the cap untouched.
            var raised = NetworkTransport.ReconnectionConfiguration.enabled
            raised.initialDelay = .seconds(60)
            raised.initialDelay = .milliseconds(500)
            #expect(raised == .enabled)
        }

        @Test("maximumAttempts counts the initial dial, including a one-attempt budget", arguments: [1, 3])
        func totalDialAttemptBudget(attempts: Int) async throws {
            let (transport, made) = Self.dialing(
                { _ in [.failed(.posix(.ECONNREFUSED))] },
                reconnection: .init(maximumAttempts: attempts, initialDelay: .zero))
            let result = await outcome(within: .seconds(30)) { try await transport.connect() }
            #expect(!result.didTimeOut)
            #expect(Self.isTransportError(result.error, wrapping: .posix(.ECONNREFUSED)))
            #expect(made.count == attempts)
            #expect(made.all.allSatisfy { $0.isCancelRequested })
            await transport.disconnect()
        }

        @Test("ReconnectionConfiguration.jitteredBackoffDelay applies equal jitter and preserves bounds")
        func testReconnectionJitteredBackoffDelay() {
            let config = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true, maximumAttempts: 5, multiplier: 2.0)
            // Attempt 2 base is 1.0s -> equal jitter in [0.5s, 1.0s].
            #expect(config.jitteredBackoffDelay(forAttempt: 2, randomUnit: { 0.0 }) == .milliseconds(500))
            #expect(config.jitteredBackoffDelay(forAttempt: 2, randomUnit: { 0.5 }) == .milliseconds(750))
            #expect(config.jitteredBackoffDelay(forAttempt: 2, randomUnit: { 1.0 }) == .seconds(1))
            // Out-of-range randomUnit is clamped to 0...1.
            #expect(config.jitteredBackoffDelay(forAttempt: 2, randomUnit: { -1.0 }) == .milliseconds(500))
            #expect(config.jitteredBackoffDelay(forAttempt: 2, randomUnit: { 2.0 }) == .seconds(1))
            // The first attempt is jittered too: attempt 1 waits `initialDelay` before jitter.
            let first = config.backoffDelay(forAttempt: 1)
            #expect(config.jitteredBackoffDelay(forAttempt: 1, randomUnit: { 1.0 }) == first)
            #expect(config.jitteredBackoffDelay(forAttempt: 1, randomUnit: { 0.0 }) == first / 2)
            // A non-finite randomUnit falls back to the full delay, not zero.
            #expect(config.jitteredBackoffDelay(forAttempt: 2, randomUnit: { .nan }) == .seconds(1))
            // Non-positive base stays .zero; huge base never traps or exceeds base.
            let zeroConfig = NetworkTransport.ReconnectionConfiguration(isEnabled: true, initialDelay: .zero)
            #expect(zeroConfig.jitteredBackoffDelay(forAttempt: 2, randomUnit: { 0.5 }) == .zero)
            let hugeConfig = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true, initialDelay: .seconds(Int64.max), maximumDelay: .seconds(Int64.max))
            #expect(hugeConfig.jitteredBackoffDelay(forAttempt: 2, randomUnit: { 1.0 }) <= hugeConfig.backoffDelay(forAttempt: 2))
        }

        @Test("ReconnectionConfiguration.enabled.backoffDelay(forAttempt:) returns Durations and clamps non-finite/huge multipliers")
        func testReconnectionConfigurationBackoffDelayDurationAndClamping() {
            let enabled = NetworkTransport.ReconnectionConfiguration.enabled
            #expect(enabled.backoffDelay(forAttempt: 1) == .milliseconds(500))
            #expect(enabled.backoffDelay(forAttempt: 2) == .milliseconds(750))
            #expect(enabled.backoffDelay(forAttempt: 3) == .milliseconds(1125))

            let nanConfig = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true, maximumAttempts: 5, multiplier: .nan)
            #expect(nanConfig.backoffDelay(forAttempt: 2) == .milliseconds(500))

            let negInfConfig = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true, maximumAttempts: 5, multiplier: -.infinity)
            #expect(negInfConfig.backoffDelay(forAttempt: 2) == .milliseconds(500))

            let infConfig = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true, maximumAttempts: 5, multiplier: .infinity)
            #expect(infConfig.backoffDelay(forAttempt: 2) == .milliseconds(500))

            let hugeConfig = NetworkTransport.ReconnectionConfiguration(
                isEnabled: true, maximumAttempts: 5, multiplier: 1e300)
            #expect(hugeConfig.backoffDelay(forAttempt: 2) == .seconds(30))
        }

        @Test("Connect Success")
        func testNetworkTransportConnectSuccess() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            try await transport.connect()

            // Verify connection state
            #expect(mockConnection.state == .ready)

            await transport.disconnect()
        }

        @Test("Connect Failure")
        func testNetworkTransportConnectFailure() async {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                reconnection: .disabled  // Disable reconnection for this test
            )

            // Simulate failure before connecting
            mockConnection.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))
            
            do {
                try await transport.connect()
                Issue.record("Expected connect to throw an error")
            } catch {
                #expect(Self.isTransportError(error, wrapping: .posix(.ECONNRESET)))
            }

            await transport.disconnect()
        }

        @Test("Send Message")
        func testNetworkTransportSendMessage() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            try await transport.connect()

            // Test sending a simple message
            let message = #"{"key":"value"}"#.data(using: .utf8)!
            try await transport.send(message)

            // Verify the message was sent with a newline delimiter
            let sentData = mockConnection.getSentData()
            #expect(sentData.count == 1)

            if sentData.count > 0 {
                let expectedOutput = message + "\n".data(using: .utf8)!
                #expect(sentData[0] == expectedOutput)
            }

            await transport.disconnect()
        }

        @Test("A send whose completion reports an error throws it")
        func testSendCompletionErrorThrows() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                reconnection: .disabled
            )
            try await transport.connect()

            mockConnection.holdSendCompletions()
            let sent = Task {
                await outcome(within: .seconds(30)) {
                    try await transport.send(Data(#"{"key":"value"}"#.utf8))
                }
            }
            #expect(await eventually { mockConnection.heldSendCount == 1 })

            let error = NWError.posix(.ECONNRESET)
            mockConnection.completeHeldSends(error: error)

            let result = await sent.value
            #expect(!result.didTimeOut, "send never finished")
            #expect(Self.isTransportError(result.error, wrapping: error))

            await transport.disconnect()
        }

        @Test("A failed send does not start a reconnect")
        func testFailedSendDoesNotReconnect() async throws {
            let (transport, made) = Self.dialing({ _ in [.ready] }, reconnection: .enabled)
            try await transport.connect()
            let first = try #require(made.latest)

            first.holdSendCompletions()
            let sent = Task {
                await outcome(within: .seconds(30)) {
                    try await transport.send(Data(#"{"key":"value"}"#.utf8))
                }
            }
            #expect(await eventually { first.heldSendCount == 1 })
            first.completeHeldSends(error: .posix(.ECONNRESET))
            let result = await sent.value
            #expect(Self.isTransportError(result.error, wrapping: .posix(.ECONNRESET)))

            // A send failure used to reconnect after 500 ms; only the receive loop does now.
            #expect(!(await eventually(within: .seconds(1.5)) { made.count > 1 }))
            #expect(!first.isCancelRequested)

            await transport.disconnect()
        }

        @Test("A send pending at disconnect() throws once the connection completes it, and the transport is then released")
        func testPendingSendAtDisconnectThrowsThenTransportIsReleased() async throws {
            let mockConnection = MockNetworkConnection()
            weak var weakTransport: NetworkTransport?
            let sent: Task<Outcome<Void>, Never>

            do {
                let transport = NetworkTransport(
                    mockConnection,
                    reconnection: .disabled
                )
                weakTransport = transport
                try await transport.connect()

                // The task of the pending send holds the transport until the send returns,
                // so the transport can't be released while it is pending.
                mockConnection.holdSendCompletions()
                sent = Task {
                    await outcome(within: .seconds(30)) {
                        try await transport.send(Data(#"{"key":"value"}"#.utf8))
                    }
                }
                #expect(await eventually { mockConnection.heldSendCount == 1 })
                await transport.disconnect()
            }

            // Cancelling a connection fails its pending sends with ECANCELED.
            let error = NWError.posix(.ECANCELED)
            mockConnection.completeHeldSends(error: error)

            let result = await sent.value
            #expect(!result.didTimeOut, "send never finished")
            #expect(Self.isTransportError(result.error, wrapping: error))

            // Once the send has returned, nothing keeps the transport alive.
            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(weakTransport == nil, "Transport was not released")
        }

        @Test("Receive Message")
        func testNetworkTransportReceiveMessage() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            // Queue a message to be received
            let message = #"{"key":"value"}"#
            let messageWithNewline = message + "\n"
            mockConnection.queueTextMessage(messageWithNewline)

            try await transport.connect()

            // Start receiving messages
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            // Get first message
            let received = try await iterator.next()
            #expect(received != nil)

            if let received = received {
                #expect(received == message.data(using: .utf8)!)
            }

            await transport.disconnect()
        }

        @Test("The transport sends only newline-delimited JSON")
        func testSendsOnlyNewlineDelimitedJSON() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)
            // A 0.12 peer's heartbeat on the receive side does not make this side send one.
            mockConnection.queueHeartbeat()
            try await transport.connect()

            let messages = [
                #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            ]
            for message in messages {
                try await transport.send(Data(message.utf8))
            }

            // 0.12 sent its first heartbeat 1 s after connecting, then every 15 s: watch for
            // longer than that first delay for anything besides the messages.
            #expect(!(await eventually(within: .seconds(2)) { mockConnection.getSentData().count > messages.count }))

            let sent = mockConnection.getSentData()
            #expect(sent.count == messages.count)
            for chunk in sent {
                #expect(chunk.last == UInt8(ascii: "\n"))
                let line = chunk.dropLast()
                #expect(!line.contains(UInt8(ascii: "\n")))
                #expect((try? JSONSerialization.jsonObject(with: Data(line))) != nil, "not JSON: \(chunk)")
            }

            await transport.disconnect()
        }

        @Test("Heartbeats read together with messages do not drop or corrupt them")
        func testHeartbeatCoalescedWithMessages() async throws {
            let messages = [
                #"{"jsonrpc":"2.0","method":"notifications/one"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/two"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/three"}"#,
            ]
            let mockConnection = MockNetworkConnection()

            // A heartbeat, then a message, in one read
            var first = NetworkTransport.Heartbeat().data
            first.append(Data((messages[0] + "\n").utf8))
            mockConnection.queueDataForReceiving(first)

            // A message, then a heartbeat, in one read
            var second = Data((messages[1] + "\n").utf8)
            second.append(NetworkTransport.Heartbeat().data)
            mockConnection.queueDataForReceiving(second)

            mockConnection.queueDataForReceiving(Data((messages[2] + "\n").utf8))

            let transport = NetworkTransport(
                mockConnection,
                reconnection: .disabled
            )
            try await transport.connect()

            let received = try await receiveMessages(messages.count, from: transport)
            #expect(received == messages)

            await transport.disconnect()
        }

        @Test("Messages interleaved with heartbeats arrive intact when a read ends at any byte")
        func testHeartbeatsInterleavedWithMessagesAtEveryOffset() async throws {
            let messages = [
                #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
                // U+1F493 encodes to the same four bytes as the heartbeat's magic prefix.
                #"{"jsonrpc":"2.0","id":2,"method":"echo","params":{"text":"\#u{1F493}"}}"#,
                #"{"jsonrpc":"2.0","method":"notifications/three"}"#,
            ]

            // 656 seconds is 656,000 ms (0x0A0280), so this timestamp contains a newline byte.
            let heartbeatWithNewline = NetworkTransport.Heartbeat(
                timestamp: Date(timeIntervalSinceReferenceDate: 656)
            ).data
            try #require(heartbeatWithNewline.contains(UInt8(ascii: "\n")))

            var bytes = NetworkTransport.Heartbeat().data
            bytes.append(Data((messages[0] + "\n").utf8))
            bytes.append(heartbeatWithNewline)
            bytes.append(NetworkTransport.Heartbeat().data)
            bytes.append(Data((messages[1] + "\n").utf8))
            bytes.append(Data((messages[2] + "\n").utf8))
            bytes.append(NetworkTransport.Heartbeat().data)

            var splits = (1..<bytes.count).map { offset in
                [Data(bytes[..<offset]), Data(bytes[offset...])]
            }
            splits.append(bytes.map { Data([$0]) })

            for chunks in splits {
                let received = try await receive(messages.count, fromReads: chunks)
                #expect(received == messages, "reads of \(chunks.map(\.count)) bytes")
                if received != messages { break }
            }
        }

        @Test("Messages and heartbeats one byte per read arrive intact")
        func testMessagesAndHeartbeatsOneBytePerRead() async throws {
            let messages = [
                #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/two"}"#,
            ]
            var bytes = NetworkTransport.Heartbeat().data
            bytes.append(Data((messages[0] + "\n").utf8))
            bytes.append(NetworkTransport.Heartbeat(timestamp: Date(timeIntervalSinceReferenceDate: 656)).data)
            bytes.append(Data((messages[1] + "\n").utf8))
            bytes.append(NetworkTransport.Heartbeat().data)

            let received = try await receive(messages.count, fromReads: bytes.map { Data([$0]) })
            #expect(received == messages)
        }

        @Test("A heartbeat whose timestamp contains 0x0A is skipped")
        func testHeartbeatWithNewlineInTimestampIsSkipped() async throws {
            let message = #"{"jsonrpc":"2.0","method":"notifications/one"}"#
            let heartbeat = NetworkTransport.Heartbeat(timestamp: Date(timeIntervalSinceReferenceDate: 656)).data
            let newline = try #require(heartbeat.firstIndex(of: UInt8(ascii: "\n")))
            let bytes = heartbeat + Data((message + "\n").utf8)

            // In one read, and split just after the newline byte of the timestamp
            for chunks in [[bytes], [Data(bytes[...newline]), Data(bytes[(newline + 1)...])]] {
                let received = try await receive(1, fromReads: chunks)
                // Without the skip, the bytes up to the timestamp's 0x0A would arrive as a line.
                #expect(received == [message], "reads of \(chunks.map(\.count)) bytes")
            }
        }

        @Test("A message that starts with U+1F493 at the start of a read is delivered")
        func testMessageWithHeartbeatMarkerAtReadStart() async throws {
            // The marker inside a message, at the start of the second read: only the start of a
            // message is checked for a heartbeat.
            let message = #"{"jsonrpc":"2.0","method":"note","params":{"text":"\#u{1F493}\#u{1F493}\#u{1F493}"}}"#
            let bytes = Data((message + "\n").utf8)
            let marker = try #require(bytes.firstRange(of: Data("\u{1F493}".utf8))).lowerBound
            let inside = try await receive(
                1, fromReads: [Data(bytes[..<marker]), Data(bytes[marker...])])
            #expect(inside == [message])

            // A line that starts with the marker and is longer than a heartbeat: its "timestamp"
            // is text, so its high bytes aren't zero, and the line is delivered whole.
            let line = "\u{1F493} is twelve bytes or more"
            let lines = try await receive(2, fromReads: [Data((line + "\n" + message + "\n").utf8)])
            #expect(lines == [line, message])
        }

        @Test("Bytes that only start like a heartbeat do not hold back the next message")
        func testPartialHeartbeatPrefixDoesNotStall() async throws {
            let message = #"{"jsonrpc":"2.0","method":"notifications/one"}"#
            let mockConnection = MockNetworkConnection()
            // The first two magic bytes, then a newline instead of the rest of a heartbeat
            mockConnection.queueDataForReceiving(Data([0xF0, 0x9F]))
            mockConnection.queueDataForReceiving(Data([0x0A]) + Data((message + "\n").utf8))

            let transport = NetworkTransport(
                mockConnection,
                reconnection: .disabled
            )
            try await transport.connect()

            let received = try await receiveMessages(2, from: transport)
            #expect(received.count == 2)
            #expect(received.last == message)

            await transport.disconnect()
        }

        @Test("A short line that starts with the magic bytes does not swallow the next message")
        func testShortLineWithMagicPrefixKeepsNextMessage() async throws {
            let message = #"{"jsonrpc":"2.0","method":"notifications/one"}"#
            // U+1F493 alone or with one more byte on a line: 5 or 6 bytes instead of 12
            for line in ["\u{1F493}", "\u{1F493}x"] {
                var bytes = Data((line + "\n").utf8)
                bytes.append(Data((message + "\n").utf8))

                var splits = [[bytes]]
                splits += (1..<bytes.count).map { offset in
                    [Data(bytes[..<offset]), Data(bytes[offset...])]
                }

                for chunks in splits {
                    let received = try await receive(2, fromReads: chunks)
                    #expect(received == [line, message], "reads of \(chunks.map(\.count)) bytes")
                    if received != [line, message] { break }
                }
            }
        }

        @Test("A heartbeat is recognized only as a whole frame at the start of the data")
        func testHeartbeatFrameRecognition() {
            let heartbeat = NetworkTransport.Heartbeat().data
            #expect(heartbeat.count == NetworkTransport.Heartbeat.encodedLength)

            // Part of the magic bytes may still become a heartbeat; other bytes may not.
            for length in 1...4 {
                #expect(NetworkTransport.Heartbeat.mayStart(heartbeat.prefix(length)))
            }
            #expect(!NetworkTransport.Heartbeat.mayStart(Data([0xF0, 0x9F, 0x0A])))
            #expect(!NetworkTransport.Heartbeat.mayStart(Data("{".utf8)))

            #expect(NetworkTransport.Heartbeat.isAtStart(of: heartbeat))
            #expect(!NetworkTransport.Heartbeat.isAtStart(of: heartbeat.prefix(11)))
            // The magic bytes, a newline and the start of a message
            #expect(!NetworkTransport.Heartbeat.isAtStart(of: Data("\u{1F493}\n{\"jsonrpc\"".utf8)))

            // The two high bytes of the little-endian milliseconds must be zero.
            let magic = Array(heartbeat.prefix(4))
            let isAtStart = NetworkTransport.Heartbeat.isAtStart(of:)
            #expect(isAtStart(Data(magic + [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0])))
            #expect(!isAtStart(Data(magic + [0, 0, 0, 0, 0, 0, 1, 0])))
            #expect(!isAtStart(Data(magic + [0, 0, 0, 0, 0, 0, 0, 1])))
            #expect(isAtStart(NetworkTransport.Heartbeat(timestamp: .distantFuture).data))

            // A slice whose indices do not start at zero
            var bytes = Data("{}\n".utf8)
            bytes.append(heartbeat)
            let slice = bytes.dropFirst(3)
            #expect(slice.startIndex == 3)
            #expect(NetworkTransport.Heartbeat.mayStart(slice))
            #expect(NetworkTransport.Heartbeat.isAtStart(of: slice))
        }

        /// Returns the messages a transport delivers when its connection reads `chunks`, until
        /// `count` arrive or two seconds pass.
        private func receive(_ count: Int, fromReads chunks: [Data]) async throws -> [String] {
            let mockConnection = MockNetworkConnection()
            for chunk in chunks {
                mockConnection.queueDataForReceiving(chunk)
            }
            let transport = NetworkTransport(mockConnection)
            try await transport.connect()
            let received = try await receiveMessages(count, from: transport, timeout: .seconds(2))
            await transport.disconnect()
            return received
        }

        /// Returns the messages `transport` delivers until `count` arrive or `timeout` passes.
        private func receiveMessages(
            _ count: Int,
            from transport: NetworkTransport,
            timeout: Duration = .seconds(5)
        ) async throws -> [String] {
            let stream = await transport.receive()
            return try await withThrowingTaskGroup(of: [String]?.self) { group in
                group.addTask {
                    // Cancelling the group ends the stream, so this returns what has arrived.
                    var received: [String] = []
                    for try await data in stream {
                        received.append(String(decoding: data, as: UTF8.self))
                        if received.count == count { break }
                    }
                    return received
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return nil
                }
                var received: [String] = []
                for try await result in group {
                    if let result { received = result }
                    group.cancelAll()
                }
                return received
            }
        }

        /// A transport whose connections are mocks: connection `index` (from 0) moves through
        /// `states(index)` when started. `made` records every connection, the first included.
        private static func dialing(
            _ states: @escaping @Sendable (_ index: Int) -> [NWConnection.State],
            defersCancellation: Bool = false,
            connectTimeout: Duration = .seconds(30),
            reconnection: NetworkTransport.ReconnectionConfiguration = .disabled
        ) -> (NetworkTransport, MadeConnections) {
            let made = MadeConnections()
            let make: @Sendable () -> MockNetworkConnection = {
                let connection = MockNetworkConnection(
                    startStates: states(made.count), defersCancellation: defersCancellation)
                made.add(connection)
                return connection
            }
            let transport = NetworkTransport(
                first: make(),
                makeConnection: make,
                connectTimeout: connectTimeout,
                reconnection: reconnection
            )
            return (transport, made)
        }

        /// Collects the messages a stream delivers, so a test can read them after it finished.
        private actor Lines {
            private(set) var values: [String] = []
            func append(_ data: Data) { values.append(String(decoding: data, as: UTF8.self)) }
        }

        private static func networkError(in error: (any Error)?) -> NWError? {
            guard case .transportError(let underlying)? = error as? MCPError else { return nil }
            return underlying as? NWError
        }

        /// Whether `error` is `MCPError.transportError` wrapping `expected`.
        private static func isTransportError(_ error: (any Error)?, wrapping expected: NWError) -> Bool {
            guard case .transportError(let wrapped)? = error as? MCPError else { return false }
            return wrapped as? NWError == expected
        }

        @Test("With reconnection on, a lost connection reconnects on a fresh connection and the stream goes on")
        func testNetworkTransportReconnection() async throws {
            let (transport, made) = Self.dialing(
                { _ in [.ready] },
                reconnection: .init(isEnabled: true, maximumAttempts: 2, multiplier: 1.0))
            try await transport.connect()
            let first = try #require(made.latest)
            let stream = await transport.receive()

            // The receive loop sees the loss and dials a fresh connection after a backoff.
            first.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))
            #expect(await eventually { made.count == 2 })
            #expect(first.isCancelRequested)

            // The fresh connection's messages arrive on the same stream.
            let message = #"{"jsonrpc":"2.0","method":"notifications/after"}"#
            try #require(made.latest).queueTextMessage(message + "\n")
            let result = await outcome(within: .seconds(10)) { () -> Data? in
                var iterator = stream.makeAsyncIterator()
                return try await iterator.next()
            }
            guard case .returned(let data?) = result else {
                Issue.record("No message after reconnecting: \(result)")
                await transport.disconnect()
                return
            }
            #expect(String(decoding: data, as: UTF8.self) == message)

            try await transport.send(Data(#"{"k":"v"}"#.utf8))
            #expect(made.latest?.getSentData().count == 1)
            #expect(first.getSentData().isEmpty)

            await transport.disconnect()
        }

        @Test("Every send path wraps a failure the same way", arguments: [
            NWError.posix(.ECONNRESET), NWError.posix(.EPIPE), NWError.posix(.ENETDOWN),
        ])
        func sendFailureWrapping(error: NWError) {
            // The batched path for messages of 1024 bytes or more runs only on a real
            // NWConnection; it builds its error with the same helper as the mock-tested path.
            let wrapped = NetworkTransport.sendFailure(error, logger: Logger(label: "test"))
            #expect(Self.isTransportError(wrapped, wrapping: error))
        }

        @Test("A reconnect after a lost connection dials at most maximumAttempts times", arguments: [1, 2])
        func reconnectAttemptBudget(attempts: Int) async throws {
            // The first connection is ready; every reconnect dial is refused.
            let (transport, made) = Self.dialing(
                { index in index == 0 ? [.ready] : [.failed(.posix(.ECONNREFUSED))] },
                reconnection: .init(maximumAttempts: attempts, initialDelay: .zero))
            try await transport.connect()
            let stream = await transport.receive()
            try #require(made.latest).simulateFailure(error: NWError.posix(.ECONNRESET))

            let finished = await outcome(within: .seconds(30)) { for try await _ in stream {} }
            #expect(!finished.didTimeOut, "the stream stayed open")
            #expect(finished.error != nil, "a failed reconnect must finish the stream with an error")
            #expect(made.count == 1 + attempts)
            #expect(made.all.allSatisfy { $0.isCancelRequested })
            await transport.disconnect()
        }

        @Test("Receive failure with reconnection disabled cancels the connection")
        func testReceiveFailureWithReconnectionDisabledCancelsConnection() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                reconnection: .disabled
            )

            try await transport.connect()

            let receiveTask = Task {
                for try await _ in await transport.receive() {}
            }

            // Fail the connection while the receive loop runs
            mockConnection.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))

            // The stream should finish with an error rather than hang
            let result = await receiveTask.result
            if case .success = result {
                Issue.record("Expected receive stream to throw after connection failure")
            }

            // The underlying connection should be released, not left open
            #expect(mockConnection.state == .cancelled)

            await transport.disconnect()
        }

        @Test("By default a lost connection finishes the stream and a failed connect() is not retried")
        func testDefaultDoesNotReconnect() async throws {
            // A connection lost after it was ready
            let (lost, lostMade) = Self.dialing { _ in [.ready] }
            try await lost.connect()
            let stream = await lost.receive()
            try #require(lostMade.latest).simulateFailure(error: NWError.posix(.ECONNRESET))
            let finished = await outcome(within: .seconds(10)) { for try await _ in stream {} }
            #expect(!finished.didTimeOut, "the stream stayed open")
            #expect(Self.isTransportError(finished.error, wrapping: .posix(.ECONNRESET)))
            #expect(lostMade.count == 1)
            #expect(lostMade.latest?.isCancelRequested == true)
            await #expect(throws: MCPError.connectionClosed) {
                try await lost.send(Data(#"{"k":"v"}"#.utf8))
            }
            await lost.disconnect()

            // A connection that fails before it is ready
            let (refused, refusedMade) = Self.dialing { _ in [.failed(.posix(.ECONNREFUSED))] }
            let result = await outcome(within: .seconds(10)) { try await refused.connect() }
            #expect(!result.didTimeOut, "connect() hung")
            #expect(Self.isTransportError(result.error, wrapping: .posix(.ECONNREFUSED)))
            #expect(refusedMade.count == 1)
            #expect(refusedMade.latest?.isCancelRequested == true)
            await refused.disconnect()
        }

        @Test("A graceful peer close finishes the stream with connectionClosed, also with reconnection on",
              arguments: [false, true])
        func testGracefulCloseFinishesStream(withLastMessage: Bool) async throws {
            let (transport, made) = Self.dialing({ _ in [.ready] }, reconnection: .enabled)
            let first = try #require(made.latest)
            let message = #"{"jsonrpc":"2.0","method":"notifications/last"}"#
            // The last bytes arrive with the close (isComplete), or the close comes alone.
            if withLastMessage { first.queueTextMessage(message + "\n") }
            first.simulatePeerClose()

            try await transport.connect()
            let stream = await transport.receive()
            let lines = Lines()
            let result = await outcome(within: .seconds(10)) {
                for try await data in stream { await lines.append(data) }
            }

            // Before, a close took the error path, which reconnected and left the stream open.
            #expect(!result.didTimeOut, "the stream stayed open")
            #expect(result.mcpError == .connectionClosed)
            #expect(await lines.values == (withLastMessage ? [message] : []))
            #expect(made.count == 1, "a graceful close dialed a new connection")
            #expect(first.isCancelRequested)
            await #expect(throws: MCPError.connectionClosed) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }

            await transport.disconnect()
        }

        @Test("A message that completes a context that isn't final keeps the stream open; a final one finishes it")
        func testMessageContextsAndFinalContext() async throws {
            // The framework's own contexts: only a final context's completion is a read close.
            #expect(!NWConnection.ContentContext.defaultMessage.isFinal)
            #expect(NWConnection.ContentContext.finalMessage.isFinal)

            // As on UDP or WebSocket: each message completes its own context, which isn't final.
            let messages = [
                #"{"jsonrpc":"2.0","method":"notifications/one"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/two"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/three"}"#,
            ]
            let mockConnection = MockNetworkConnection()
            mockConnection.queueMessage(
                Data((messages[0] + "\n").utf8), context: NWConnection.ContentContext(identifier: "datagram"))
            // An empty message completes its context too, and isn't a close either.
            mockConnection.queueMessage(Data(), context: NWConnection.ContentContext(identifier: "empty"))
            mockConnection.queueMessage(Data((messages[1] + "\n").utf8), context: .defaultMessage)
            mockConnection.queueMessage(Data((messages[2] + "\n").utf8), context: .finalMessage)

            let transport = NetworkTransport(mockConnection)
            try await transport.connect()
            let stream = await transport.receive()
            let lines = Lines()
            let result = await outcome(within: .seconds(10)) {
                for try await data in stream { await lines.append(data) }
            }

            // Before, the first completed message finished the stream.
            #expect(!result.didTimeOut, "the final context did not finish the stream")
            #expect(await lines.values == messages)
            #expect(result.mcpError == .connectionClosed)
            #expect(mockConnection.isCancelRequested)

            await transport.disconnect()
        }

        @Test("connect() while the receive loop reconnects throws and dials nothing")
        func testConnectDuringReconnectThrows() async throws {
            // The first connection is lost; the reconnect's connection waits until the test
            // makes it ready.
            let (transport, made) = Self.dialing(
                { index in index == 0 ? [.ready] : [.waiting(.posix(.ENETDOWN))] },
                reconnection: .init(isEnabled: true, maximumAttempts: 5, multiplier: 1.0))
            try await transport.connect()
            let first = try #require(made.latest)
            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            #expect(await eventually { made.count == 2 })
            let reconnecting = try #require(made.latest)

            // The transport is still the caller's connection: connect() throws, and dials nothing.
            let result = await outcome(within: .seconds(5)) { try await transport.connect() }
            #expect(!result.didTimeOut, "connect() hung")
            #expect(result.mcpError == .alreadyConnected)
            #expect(made.count == 2)
            #expect(!reconnecting.isCancelRequested, "connect() cancelled the reconnect's connection")

            // A send meanwhile throws, without waiting for the reconnect.
            await #expect(throws: MCPError.notConnected) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }

            // Once the reconnect completes, sends go to the new connection.
            reconnecting.simulateReady()
            #expect(
                await eventually {
                    (try? await transport.send(Data(#"{"k":"v"}"#.utf8))) != nil
                })
            #expect(reconnecting.getSentData().count == 1)

            await transport.disconnect()
        }

        @Test("disconnect() cancels the receive loop, which reads no more")
        func testDisconnectCancelsReceiveLoop() async throws {
            // The deferring mock reports no .cancelled, as NWConnection may not in time, so only
            // the transport's own state can stop the loop.
            let mockConnection = MockNetworkConnection(defersCancellation: true)
            let transport = NetworkTransport(mockConnection)
            try await transport.connect()
            #expect(await eventually { mockConnection.receiveCount > 0 })
            let loop = try #require(await transport.receiveLoopTask)

            await transport.disconnect()
            #expect(loop.isCancelled)
            let ended = await outcome(within: .seconds(5)) { await loop.value }
            #expect(!ended.didTimeOut, "the receive loop kept running after disconnect()")

            let reads = mockConnection.receiveCount
            #expect(!(await eventually(within: .milliseconds(500)) { mockConnection.receiveCount > reads }))
        }

        @Test("Multiple Messages")
        func testNetworkTransportMultipleMessages() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            // Queue multiple messages
            let messages = [
                #"{"id":1,"method":"test1"}"#,
                #"{"id":2,"method":"test2"}"#,
                #"{"id":3,"method":"test3"}"#,
            ]

            for message in messages {
                mockConnection.queueTextMessage(message + "\n")
            }

            try await transport.connect()

            // Receive and verify all messages
            let stream = await transport.receive()
            var receiveCount = 0

            for try await data in stream {
                if let receivedStr = String(data: data, encoding: .utf8) {
                    #expect(messages.contains(receivedStr))
                    receiveCount += 1

                    if receiveCount >= messages.count {
                        break
                    }
                }
            }

            await transport.disconnect()
        }

        @Test("Disconnect During Receive")
        func testNetworkTransportDisconnectDuringReceive() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            try await transport.connect()

            // Start a task to receive messages
            let receiveTask = Task {
                var count = 0
                for try await _ in await transport.receive() {
                    count += 1
                    if count > 10 {
                        // Prevent infinite loop in test
                        break
                    }
                }
            }

            // Let the receive loop start
            try await Task.sleep(for: .milliseconds(100))

            // Disconnect while receiving
            await transport.disconnect()

            // Wait for the receive task to complete
            _ = await receiveTask.result
        }

        @Test("Partial Message Reception")
        func testPartialMessageReception() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            try await transport.connect()

            // Split a message into multiple parts
            let message = #"{"key":"value"}"#
            let parts = [
                message.prefix(5).data(using: .utf8)!,
                message.dropFirst(5).data(using: .utf8)!,
                "\n".data(using: .utf8)!,
            ]

            // Queue the parts
            for part in parts {
                mockConnection.queueDataForReceiving(part)
            }

            // Start receiving messages
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            // Get the complete message
            let received = try await iterator.next()
            #expect(received != nil)
            if let received = received {
                #expect(received == message.data(using: .utf8)!)
            }

            await transport.disconnect()
        }

        @Test("Large Message Handling")
        func testLargeMessageHandling() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            try await transport.connect()

            // Create a large message (larger than typical receive buffer)
            let largeMessage = String(repeating: "x", count: 100_000)
            let messageWithNewline = largeMessage + "\n"
            mockConnection.queueTextMessage(messageWithNewline)

            // Start receiving messages
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            // Get the message
            let received = try await iterator.next()
            #expect(received != nil)
            if let received = received {
                #expect(received.count == largeMessage.count)
            }

            await transport.disconnect()
        }

        @Test("Receive buffer releases parsed messages")
        func testReceiveBufferStaysBounded() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            // Chunks end mid-message, so some reads leave a partial message buffered.
            let messageCount = 5000
            let bytes = Data(
                (0..<messageCount).map { #"{"jsonrpc":"2.0","id":\#($0),"method":"ping"}"# + "\n" }
                    .joined().utf8)
            for start in stride(from: 0, to: bytes.count, by: 1000) {
                mockConnection.queueDataForReceiving(
                    Data(bytes[start..<min(start + 1000, bytes.count)]))
            }

            try await transport.connect()
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            for _ in 0..<messageCount {
                _ = try await iterator.next()
            }

            // Every message was parsed; before the fix the buffer spanned every byte received.
            #expect(await transport.receiveBufferSpan <= 1000)
            await transport.disconnect()
        }

        @Test("With reconnection on, a failed attempt retries on a fresh connection with backoff")
        func testReconnectionBackoff() async throws {
            // Two refused connections, then one that connects
            let (transport, made) = Self.dialing(
                { index in index < 2 ? [.failed(.posix(.ECONNREFUSED))] : [.ready] },
                reconnection: .init(isEnabled: true, maximumAttempts: 3, multiplier: 2.0))

            let start = ContinuousClock.now
            let result = await outcome(within: .seconds(20)) { try await transport.connect() }
            let elapsed = ContinuousClock.now - start

            #expect(!result.didTimeOut, "connect() hung")
            #expect(result.error == nil, "connect() should succeed on the third connection")
            #expect(made.count == 3)
            #expect(made.all.prefix(2).allSatisfy { $0.isCancelRequested })
            // Equal jitter over 0.5 s, then 1.0 s: at least 0.75 s between the attempts
            #expect(elapsed >= .milliseconds(750), "the retries did not back off: \(elapsed)")
            try await transport.send(Data(#"{"k":"v"}"#.utf8))
            #expect(made.latest?.getSentData().count == 1)

            await transport.disconnect()
        }

        @Test("connect() retries on a fresh connection instead of restarting the cancelled one")
        func testConnectRetriesOnFreshConnection() async throws {
            // The first connection is refused; the fresh one the retry dials connects.
            let made = MadeConnections()
            let first = MockNetworkConnection(startState: .failed(.posix(.ECONNREFUSED)))
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection()
                    made.add(connection)
                    return connection
                },
                reconnection: .init(isEnabled: true, maximumAttempts: 2, multiplier: 1.0)
            )

            // Restarting the cancelled first connection would report no state, so connect()
            // would hang instead of returning.
            let result = await outcome(within: .seconds(10)) { try await transport.connect() }
            #expect(!result.didTimeOut, "connect() hung on the cancelled connection")
            #expect(result.error == nil, "connect() should succeed on the fresh connection")
            #expect(made.count == 2)
            #expect(first.isCancelRequested)
            try await transport.send(Data(#"{"k":"v"}"#.utf8))
            #expect(made.latest?.getSentData().count == 1)

            await transport.disconnect()
        }

        @Test("A waiting connection uses no attempt")
        func testWaitingUsesNoAttempt() async throws {
            // One retry in all. The first connection waits three times, then is refused; the
            // second waits, then connects. If a wait used an attempt, the budget would run out
            // on the first connection.
            let waiting = NWConnection.State.waiting(.posix(.ENETDOWN))
            let (transport, made) = Self.dialing(
                { index in
                    index == 0
                        ? [waiting, waiting, waiting, .failed(.posix(.ECONNREFUSED))] : [waiting, .ready]
                },
                reconnection: .init(isEnabled: true, maximumAttempts: 2, multiplier: 1.0))

            let result = await outcome(within: .seconds(10)) { try await transport.connect() }
            #expect(!result.didTimeOut, "connect() hung")
            #expect(result.error == nil, "connect() should succeed on the second connection")
            #expect(made.count == 2)

            await transport.disconnect()
        }

        @Test("A waiting connection that becomes ready before the timeout connects")
        func testWaitingThenReadyConnects() async throws {
            // As while the Local Network prompt is up: the connection waits, then the user allows
            // access and NWConnection becomes ready by itself, with reconnection off.
            let (transport, made) = Self.dialing { _ in [.waiting(.posix(.ENETDOWN))] }
            let first = try #require(made.latest)

            let connecting = Task {
                await outcome(within: .seconds(10)) { try await transport.connect() }
            }
            #expect(await eventually { first.state == .waiting(.posix(.ENETDOWN)) })
            first.simulateReady()

            let result = await connecting.value
            #expect(!result.didTimeOut, "connect() hung")
            #expect(result.error == nil, "connect() should succeed once the connection is ready")
            #expect(made.count == 1)
            #expect(!first.isCancelRequested)
            try await transport.send(Data(#"{"k":"v"}"#.utf8))
            #expect(first.getSentData().count == 1)

            await transport.disconnect()
        }

        @Test("A huge connectTimeout such as .seconds(Int64.max) does not trap and connects")
        func testHugeConnectionTimeoutDoesNotTrap() async throws {
            let (transport, made) = Self.dialing(
                { _ in [.waiting(.posix(.ENETDOWN))] },
                connectTimeout: .seconds(Int64.max))
            let first = try #require(made.latest)

            let connecting = Task {
                await outcome(within: .seconds(10)) { try await transport.connect() }
            }
            #expect(await eventually { first.state == .waiting(.posix(.ENETDOWN)) })
            first.simulateReady()

            let result = await connecting.value
            #expect(!result.didTimeOut, "connect() hung")
            #expect(result.error == nil, "connect() failed: \(result)")
            await transport.disconnect()
        }

        @Test("Non-finite or huge multiplier does not trap in Duration.seconds")
        func testNonFiniteOrHugeBackoffMultiplierDoesNotTrap() async throws {
            // Non-finite multipliers clamp to one, so every retry waits the 0.5 s initial
            // delay and the third dial connects. 1e300 caps the second wait at maximumDelay
            // (30 s), so connectTimeout ends connect() first. The outer bound stays above
            // connectTimeout so a hang fails here, not in a generic test timeout.
            for multiplier in [Double.infinity, 1e300, Double.nan] {
                let (transport, made) = Self.dialing(
                    { attempt in attempt < 2 ? [.failed(.posix(.ECONNREFUSED))] : [.ready] },
                    connectTimeout: !multiplier.isFinite ? .seconds(10) : .milliseconds(1200),
                    reconnection: .init(isEnabled: true, maximumAttempts: 3, multiplier: multiplier))
                let result = await outcome(within: .seconds(30)) { try await transport.connect() }
                #expect(!result.didTimeOut, "connect() hung for multiplier \(multiplier)")
                if !multiplier.isFinite {
                    #expect(result.error == nil, "Non-finite multiplier should clamp to one and connect: \(result)")
                    #expect(made.count == 3)
                } else {
                    #expect(Self.networkError(in: result.error) != nil, "Huge backoff should time out cleanly: \(result)")
                    #expect(made.count == 2)
                }
                await transport.disconnect()
            }
        }

        @Test("Repeated empty reads on a non-ready connection cancel it and finish the stream with connectionClosed")
        func testEmptyReadsOnNonReadyConnectionExit() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)
            try await transport.connect()
            let stream = await transport.receive()

            // Transition away from .ready while no data is queued: after consecutive empty reads,
            // readMessages() cancels the connection and finishes the stream with connectionClosed.
            mockConnection.simulateWaiting(.posix(.ENETDOWN))

            let ended = await outcome(within: .seconds(10)) {
                for try await _ in stream {}
            }
            #expect(ended.mcpError == .connectionClosed, "Got \(ended)")
            #expect(mockConnection.isCancelRequested)
            await transport.disconnect()
        }

        @Test("connect() to a peer it can't reach throws once connectTimeout passes")
        func testNetworkTransportConnectUnreachable() async throws {
            // Nothing listens on the discard port, so the connection never reaches .ready: it
            // waits, or fails at once.
            let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
            let transport = NetworkTransport(
                connection: connection,
                connectTimeout: .milliseconds(200)
            )

            let result = await outcome(within: .seconds(20)) {
                try await transport.connect()
            }
            #expect(!result.didTimeOut, "connect() must not hang")
            #expect(Self.networkError(in: result.error) != nil, "connect() should wrap its NWError: \(String(describing: result.error))")

            await transport.disconnect()
        }

        @Test("On timeout connect() throws the last NWError it saw")
        func testTimeoutThrowsLastError() async throws {
            let (waited, _) = Self.dialing(
                { _ in [.waiting(.posix(.ECONNREFUSED)), .waiting(.posix(.ENETDOWN))] },
                connectTimeout: .milliseconds(300))
            let waitedResult = await outcome(within: .seconds(10)) { try await waited.connect() }
            #expect(!waitedResult.didTimeOut, "connect() hung")
            #expect(Self.isTransportError(waitedResult.error, wrapping: .posix(.ENETDOWN)))
            await waited.disconnect()

            // With no error seen, ETIMEDOUT
            let (preparing, preparingMade) = Self.dialing(
                { _ in [.preparing] }, connectTimeout: .milliseconds(300))
            let preparingResult = await outcome(within: .seconds(10)) { try await preparing.connect() }
            #expect(!preparingResult.didTimeOut, "connect() hung")
            #expect(Self.isTransportError(preparingResult.error, wrapping: .posix(.ETIMEDOUT)))
            #expect(preparingMade.latest?.isCancelRequested == true)
            await preparing.disconnect()
        }

        @Test("connectTimeout caps connect() across attempts, waits and backoff")
        func testConnectionTimeoutCapsConnect() async throws {
            // Two refused connections with a 0.5 s backoff after each, then one that waits for
            // good, under a budget of 50 attempts that alone would take far longer.
            let timeout = Duration.seconds(2.5)
            let (transport, made) = Self.dialing(
                { index in
                    index < 2
                        ? [.waiting(.posix(.ENETUNREACH)), .failed(.posix(.ECONNREFUSED))]
                        : [.waiting(.posix(.ENETDOWN))]
                },
                connectTimeout: timeout,
                reconnection: .init(isEnabled: true, maximumAttempts: 50, multiplier: 1.0))

            let start = ContinuousClock.now
            let result = await outcome(within: .seconds(20)) { try await transport.connect() }
            let elapsed = ContinuousClock.now - start

            #expect(!result.didTimeOut, "connect() hung")
            #expect(Self.isTransportError(result.error, wrapping: .posix(.ENETDOWN)))
            #expect(elapsed >= timeout)
            #expect(elapsed < timeout + .seconds(5), "connect() ran past its timeout: \(elapsed)")
            #expect(made.count == 3)
            #expect(made.all.allSatisfy { $0.isCancelRequested })

            await transport.disconnect()
        }

        @Test("connectTimeout caps a reconnect from the receive loop, which then finishes the stream")
        func testConnectionTimeoutCapsReconnect() async throws {
            // The first connection is lost; every later one waits for good.
            let timeout = Duration.seconds(1.5)
            let (transport, made) = Self.dialing(
                { index in index == 0 ? [.ready] : [.waiting(.posix(.ENETDOWN))] },
                connectTimeout: timeout,
                reconnection: .init(isEnabled: true, maximumAttempts: 5, multiplier: 1.0))
            try await transport.connect()
            let first = try #require(made.latest)
            let stream = await transport.receive()

            let start = ContinuousClock.now
            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            // Before, a reconnect that failed left the stream open, and the client waited forever.
            let result = await outcome(within: .seconds(20)) { for try await _ in stream {} }
            let elapsed = ContinuousClock.now - start

            #expect(!result.didTimeOut, "the stream stayed open")
            #expect(Self.isTransportError(result.error, wrapping: .posix(.ENETDOWN)))
            #expect(elapsed >= timeout)
            // A waiting connection uses no attempt, so the reconnect dialed one connection.
            #expect(made.count == 2)
            #expect(made.latest?.isCancelRequested == true)
            await #expect(throws: MCPError.connectionClosed) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }

            await transport.disconnect()
        }

        @Test("Cancelling a waiting connect() throws CancellationError and cancels the connection")
        func testCancellingWaitingConnect() async throws {
            let (transport, made) = Self.dialing { _ in [.waiting(.posix(.ENETDOWN))] }
            let first = try #require(made.latest)

            let connecting = Task { try await transport.connect() }
            #expect(await eventually { first.state == .waiting(.posix(.ENETDOWN)) })
            connecting.cancel()

            let result = await outcome(within: .seconds(10)) { try await connecting.value }
            #expect(!result.didTimeOut, "connect() hung after its task was cancelled")
            #expect(result.error is CancellationError)
            #expect(first.isCancelRequested)
            #expect(made.count == 1)
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }

            await transport.disconnect()
        }

        @Test("disconnect() during connect() dials nothing more and cancels the connection")
        func testDisconnectDuringWaitingConnect() async throws {
            // The deferring mock reports no .cancelled, as NWConnection may not in time, so only
            // disconnect() itself can end the wait.
            let (transport, made) = Self.dialing(
                { _ in [.waiting(.posix(.ENETDOWN))] }, defersCancellation: true,
                reconnection: .enabled)
            let first = try #require(made.latest)

            let connecting = Task {
                await outcome(within: .seconds(20)) { try await transport.connect() }
            }
            #expect(await eventually { first.state == .waiting(.posix(.ENETDOWN)) })
            await transport.disconnect()

            let result = await outcome(within: .seconds(5)) { await connecting.value }
            guard case .returned(let connected) = result else {
                Issue.record("connect() kept waiting after disconnect()")
                return
            }
            #expect(connected.mcpError == .connectionClosed)
            #expect(first.isCancelRequested)
            #expect(made.count == 1)
        }

        @Test("connect() after a failed connect() dials fresh instead of hanging on the cancelled one")
        func testConnectAfterFailedConnectDialsFresh() async throws {
            // Every connection is refused, so each connect() fails and cancels its connection.
            // Like NWConnection, the mocks do not report .cancelled from cancel() itself, so the
            // transport cannot learn from `state` that the connection was cancelled.
            let made = MadeConnections()
            let first = MockNetworkConnection(
                startState: .failed(.posix(.ECONNREFUSED)), defersCancellation: true)
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection(
                        startState: .failed(.posix(.ECONNREFUSED)), defersCancellation: true)
                    made.add(connection)
                    return connection
                },
                reconnection: .disabled
            )

            let firstConnect = await outcome(within: .seconds(10)) { try await transport.connect() }
            #expect(!firstConnect.didTimeOut, "first connect() hung")
            #expect(firstConnect.error != nil, "first connect() should throw")
            #expect(first.isCancelRequested)
            #expect(first.state != .cancelled)

            // A second connect() must dial a fresh connection rather than call start() on the
            // cancelled one, which emits no state and would hang on the state stream forever.
            let secondConnect = await outcome(within: .seconds(10)) { try await transport.connect() }
            #expect(!secondConnect.didTimeOut, "second connect() hung on the cancelled connection")
            #expect(secondConnect.error != nil, "second connect() should throw")
            #expect(made.count == 2, "second connect() should dial exactly one fresh connection")

            await transport.disconnect()
        }

        @Test("A cancelled mock connection reports no state when started again")
        func testMockConnectionDoesNotRestartAfterCancel() {
            // The real NWConnection cannot be restarted after cancel(); the mock must match it,
            // otherwise the retry tests would pass against the old restart-in-place bug.
            // start() drives its handler synchronously, so no wait is needed to observe the result.
            let mock = MockNetworkConnection()
            mock.cancel()
            #expect(mock.state == .cancelled)
            mock.start(queue: .main)
            // start() after cancel() is a no-op: the state stays .cancelled (without the guard it
            // would move to .ready).
            #expect(mock.state == .cancelled)
        }

        @Test("disconnect() during connect()'s backoff stops it instead of dialing on")
        func testDisconnectDuringConnectBackoffStops() async throws {
            // Every connection is refused, so connect() spends its time in the backoff between
            // attempts, with a budget far longer than the test's bound.
            let made = MadeConnections()
            let first = MockNetworkConnection(startState: .failed(.posix(.ECONNREFUSED)))
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection(startState: .failed(.posix(.ECONNREFUSED)))
                    made.add(connection)
                    return connection
                },
                reconnection: .init(isEnabled: true, maximumAttempts: 50, multiplier: 2.0)
            )

            let connected = Task {
                await outcome(within: .seconds(30)) { try await transport.connect() }
            }
            // Wait until at least one retry has been dialed, so connect() is in its backoff.
            #expect(await eventually { made.count >= 2 })
            await transport.disconnect()
            let dialedAtDisconnect = made.count

            // connect() returns promptly (throws) rather than running the 50-attempt budget, and
            // builds no further connection once disconnect() has run. Without the `!isStopping`
            // guard before `replaceConnection()`, the loop dials one more connection after the
            // backoff, so the count grows by one.
            let result = await outcome(within: .seconds(5)) { await connected.value }
            #expect(!result.didTimeOut, "connect() kept dialing after disconnect()")
            #expect(made.count == dialedAtDisconnect, "connect() dialed after disconnect()")
        }

        @Test("connect() cancelled while the connection is preparing throws instead of succeeding")
        func testCancelledConnectThrows() async throws {
            let mock = MockNetworkConnection(startState: .preparing)
            let transport = NetworkTransport(
                mock,
                reconnection: .disabled
            )

            let connecting = Task { try await transport.connect() }
            #expect(await eventually { mock.state == .preparing })
            connecting.cancel()

            // Cancelling the task ends the state stream without a terminal state. connect() must
            // throw and release the connection, not return as if connected.
            let result = await outcome(within: .seconds(10)) { try await connecting.value }
            #expect(!result.didTimeOut, "connect() hung after its task was cancelled")
            #expect(result.error is CancellationError, "connect() should throw CancellationError")
            #expect(mock.state == .cancelled, "the preparing connection should be cancelled")
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }

            await transport.disconnect()
        }

        @Test("A .ready delivered after disconnect() does not mark the transport connected")
        func testReadyAfterDisconnectIsIgnored() async throws {
            // The real NWConnection delivers states on its queue, so a .ready it sent before
            // cancel() can reach the transport after disconnect(). The deferring mock reports no
            // .cancelled from cancel(), which lets the test deliver that late .ready.
            let mock = MockNetworkConnection(startState: .preparing, defersCancellation: true)
            let transport = NetworkTransport(
                mock,
                reconnection: .disabled
            )

            let connecting = Task {
                await outcome(within: .seconds(10)) { try await transport.connect() }
            }
            #expect(await eventually { mock.state == .preparing })
            await transport.disconnect()
            mock.simulateReady()

            let result = await connecting.value
            #expect(!result.didTimeOut, "connect() hung")
            #expect(result.error != nil, "connect() should throw once disconnect() has run")
            await #expect(throws: MCPError.self) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }
        }

        @Test("connect() after disconnect() throws and dials nothing")
        func testConnectAfterDisconnectBeforeConnect() async throws {
            // A transport serves one connection: disconnect(), even before connect(), closes it.
            // The deferring mock reports no .cancelled, like NWConnection right after cancel(),
            // so a connect() that dialed on the cancelled connection would hang.
            let made = MadeConnections()
            let first = MockNetworkConnection(defersCancellation: true)
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection(defersCancellation: true)
                    made.add(connection)
                    return connection
                },
                reconnection: .disabled
            )

            await transport.disconnect()
            #expect(first.isCancelRequested)

            let result = await outcome(within: .seconds(10)) { try await transport.connect() }
            #expect(!result.didTimeOut, "connect() hung on the connection disconnect() cancelled")
            #expect(result.error as? MCPError == .connectionClosed)
            #expect(made.count == 1)
            await #expect(throws: MCPError.connectionClosed) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }

            await transport.disconnect()
        }

        @Test("A second connect() while one is dialing throws instead of replacing its connection")
        func testConcurrentConnectIsRejected() async throws {
            let made = MadeConnections()
            let first = MockNetworkConnection(startState: .preparing)
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection(startState: .preparing)
                    made.add(connection)
                    return connection
                },
                reconnection: .disabled
            )

            let firstConnect = Task {
                await outcome(within: .seconds(10)) { try await transport.connect() }
            }
            #expect(await eventually { first.state == .preparing })

            // The second call must not cancel the connection the first is waiting on and dial
            // another, which would leave the two cancelling each other's attempts.
            let secondConnect = await outcome(within: .seconds(5)) { try await transport.connect() }
            #expect(!secondConnect.didTimeOut, "second connect() replaced the connection and hung")
            #expect(secondConnect.mcpError == .alreadyConnected, "second connect() should throw alreadyConnected, got \(secondConnect)")
            #expect(made.count == 1, "second connect() dialed a connection")
            #expect(!first.isCancelRequested, "second connect() cancelled the first one's connection")

            // The first connect() still completes on its connection.
            first.simulateReady()
            let result = await firstConnect.value
            #expect(!result.didTimeOut, "first connect() hung")
            #expect(result.error == nil, "first connect() should succeed")
            try await transport.send(Data(#"{"k":"v"}"#.utf8))
            #expect(first.getSentData().count == 1)

            await transport.disconnect()
        }

        @Test("Resource Cleanup")
        func testResourceCleanup() async throws {
            weak var weakConnection: MockNetworkConnection?

            do {
                let mockConnection = MockNetworkConnection()
                weakConnection = mockConnection

                // Create and use transport in a separate scope
                let transport = NetworkTransport(mockConnection)

                try await transport.connect()
                await transport.disconnect()
            }

            // Wait for potential async cleanup
            let deadline = ContinuousClock.now + .seconds(30)
            while weakConnection != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }

            // Verify connection is cleaned up
            #expect(weakConnection == nil, "Connection was not properly cleaned up")
        }

        @Test("A message received in many pieces is searched for its newline once")
        func testLongMessageIsSearchedOnce() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            // A heartbeat, then a message of 1 MiB of text in pieces of 1000 bytes.
            let message = Data(
                (#"{"jsonrpc":"2.0","method":"note","params":{"text":""#
                    + String(repeating: "a", count: 1 << 20) + #""}}"#).utf8)
            let bytes = message + Data("\n".utf8)
            mockConnection.queueHeartbeat()
            for start in stride(from: 0, to: bytes.count, by: 1000) {
                mockConnection.queueDataForReceiving(
                    Data(bytes[start..<min(start + 1000, bytes.count)]))
            }

            try await transport.connect()
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()
            let searched = await transport.searchedByteCount

            #expect(received == message)
            // Each byte of the message once, the newline included, and the heartbeat not at
            // all. Before the fix each read searched the whole buffer again, more than 500 MiB.
            #expect(searched == message.count + 1)
            await transport.disconnect()
        }

        @Test("A message longer than 16 MiB ends the receive stream and cancels the connection")
        func testMessageOverLimitEndsStream() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            // One byte over the limit and no newline: the limit holds before a message ends.
            let piece = Data(repeating: UInt8(ascii: "a"), count: 1 << 20)
            for _ in 0..<(NetworkTransport.maxMessageLength / piece.count) {
                mockConnection.queueDataForReceiving(piece)
            }
            mockConnection.queueDataForReceiving(Data("a".utf8))

            try await transport.connect()
            let stream = await transport.receive()
            // Before the fix the transport kept reading into its buffer and the stream stayed open.
            let result = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }

            #expect(
                result.mcpError
                    == .internalError(NetworkTransport.messageTooLong(limit: NetworkTransport.maxMessageLength)))
            #expect(mockConnection.state == .cancelled)
            await transport.disconnect()
        }

        @Test("A message that ends past 16 MiB in the read that completes it ends the receive stream")
        func testCompletedMessageOverLimitEndsStream() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            // The first read stays under the limit; the second ends the message one byte past
            // it and carries the next message, which must not be delivered.
            let limit = NetworkTransport.maxMessageLength
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "a"), count: limit - 1))
            mockConnection.queueDataForReceiving(
                Data(("aa\n" + #"{"jsonrpc":"2.0","method":"ping","id":1}"# + "\n").utf8))

            try await transport.connect()
            let stream = await transport.receive()
            let delivered = Counter()
            let result = await outcome(within: .seconds(30)) {
                for try await _ in stream { await delivered.increment() }
            }
            let deliveredCount = await delivered.value

            #expect(
                result.mcpError
                    == .internalError(NetworkTransport.messageTooLong(limit: NetworkTransport.maxMessageLength)))
            #expect(deliveredCount == 0)
            #expect(mockConnection.state == .cancelled)
            await transport.disconnect()
        }

        @Test("A message of exactly 16 MiB is delivered")
        func testMessageAtLimitIsDelivered() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(mockConnection)

            let limit = NetworkTransport.maxMessageLength
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "a"), count: limit))
            mockConnection.queueDataForReceiving(Data("\n".utf8))

            try await transport.connect()
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()

            #expect(received?.count == limit)
            await transport.disconnect()
        }

        @Test("With maximumMessageLength Int.max a message longer than 16 MiB is delivered")
        func testUnlimitedLengthDeliversLongerMessage() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                maximumMessageLength: Int.max
            )

            let limit = NetworkTransport.maxMessageLength
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "a"), count: limit + 1))
            mockConnection.queueDataForReceiving(Data("\n".utf8))

            try await transport.connect()
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()
            let received = try await iterator.next()

            #expect(received?.count == limit + 1)
            #expect(mockConnection.state != .cancelled)
            await transport.disconnect()
        }

        @Test("A maximumMessageLength larger than 16 MiB raises the message limit to that length")
        func testLargerMaximumRaisesMessageLimit() async throws {
            let maximum = 20 << 20
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                maximumMessageLength: maximum
            )

            // A message longer than 16 MiB but within the maximum arrives; one longer than the
            // maximum ends the stream.
            let delivered = NetworkTransport.maxMessageLength + 1
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "a"), count: delivered))
            mockConnection.queueDataForReceiving(Data("\n".utf8))
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "b"), count: maximum + 1))

            try await transport.connect()
            let stream = await transport.receive()
            let sizes = Messages()
            let result = await outcome(within: .seconds(30)) {
                for try await message in stream { await sizes.append(message.count) }
            }
            let receivedSizes = await sizes.values

            #expect(receivedSizes == [delivered])
            #expect(result.mcpError == .internalError(NetworkTransport.messageTooLong(limit: maximum)))
            #expect(mockConnection.state == .cancelled)
            await transport.disconnect()
        }

        @Test("A maximumMessageLength smaller than 16 MiB lowers the message limit to that length")
        func testSmallerMaximumLowersMessageLimit() async throws {
            let maximum = 100
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                maximumMessageLength: maximum
            )

            // A message of exactly the maximum arrives; the next, one byte longer, ends the stream.
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "a"), count: maximum) + Data("\n".utf8))
            mockConnection.queueDataForReceiving(
                Data(repeating: UInt8(ascii: "b"), count: maximum + 1) + Data("\n".utf8))

            try await transport.connect()
            let stream = await transport.receive()
            let sizes = Messages()
            let result = await outcome(within: .seconds(30)) {
                for try await message in stream { await sizes.append(message.count) }
            }

            #expect(await sizes.values == [maximum])
            #expect(result.mcpError == .internalError("Message longer than 100 bytes"))
            #expect(mockConnection.state == .cancelled)
            await transport.disconnect()
        }

        @Test("NWConnection.batch sends messages >= 1024 bytes intact with newline framing", .timeLimit(.minutes(2)))
        func testRealNWConnectionBatchSendLargeMessage() async throws {
            let queue = DispatchQueue(label: "test.nw.batch")
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: params)

            let (acceptedStream, acceptedContinuation) = AsyncStream<NWConnection>.makeStream()
            listener.newConnectionHandler = { conn in
                acceptedContinuation.yield(conn)
                acceptedContinuation.finish()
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
                acceptedContinuation.finish()
                listener.cancel()
            }

            let clientConn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            let clientTransport = NetworkTransport(connection: clientConn)
            try await clientTransport.connect()
            defer { Task { await clientTransport.disconnect() } }

            let serverConn = try #require(await acceptedStream.first { _ in true })
            let serverTransport = NetworkTransport(connection: serverConn)
            try await serverTransport.connect()
            defer { Task { await serverTransport.disconnect() } }

            // Exercise both the < 1024-byte copy path and the >= 1024-byte NWConnection.batch path.
            let small = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
            let large = Data(#"{"jsonrpc":"2.0","id":2,"result":{"blob":""#.utf8)
                + Data(repeating: UInt8(ascii: "x"), count: 4096)
                + Data(#""}}"#.utf8)
            #expect(small.count < 1024)
            #expect(large.count >= 1024)

            let stream = await serverTransport.receive()
            try await clientTransport.send(small)
            try await clientTransport.send(large)

            var received: [Data] = []
            for try await msg in stream {
                received.append(msg)
                if received.count == 2 { break }
            }
            #expect(received == [small, large])
        }

        // MARK: - Pre-existing Connection State & Disconnect Races

        /// A `NetworkConnectionProtocol` double that matches real `NWConnection` lifecycle
        /// semantics: `start(queue:)` never re-emits state for an already-started or terminal
        /// connection, and counts invocations so tests can assert `start(queue:)` was not called.
        private final class InspectableNetworkConnection: NetworkConnectionProtocol, Sendable {
            private struct Storage {
                var state: NWConnection.State
                var stateUpdateHandler: (@Sendable (NWConnection.State) -> Void)?
                var startCallCount = 0
            }

            private let storage: Mutex<Storage>

            init(initialState: NWConnection.State) {
                self.storage = Mutex(Storage(state: initialState))
            }

            var state: NWConnection.State {
                storage.withLock { $0.state }
            }

            var currentPath: NWPath? { nil }

            var stateUpdateHandler: (@Sendable (NWConnection.State) -> Void)? {
                get { storage.withLock { $0.stateUpdateHandler } }
                set { storage.withLock { $0.stateUpdateHandler = newValue } }
            }

            var startCallCount: Int {
                storage.withLock { $0.startCallCount }
            }

            func start(queue: DispatchQueue) {
                storage.withLock { $0.startCallCount += 1 }
            }

            func cancel() {
                let handler = storage.withLock { s -> (@Sendable (NWConnection.State) -> Void)? in
                    s.state = .cancelled
                    return s.stateUpdateHandler
                }
                handler?(.cancelled)
            }

            func transition(to newState: NWConnection.State) {
                let handler = storage.withLock { s -> (@Sendable (NWConnection.State) -> Void)? in
                    s.state = newState
                    return s.stateUpdateHandler
                }
                handler?(newState)
            }

            func send(
                content: Data?, contentContext: NWConnection.ContentContext, isComplete: Bool,
                completion: NWConnection.SendCompletion
            ) {
                if case .contentProcessed(let handler) = completion {
                    handler(nil)
                }
            }

            func receive(
                minimumIncompleteLength: Int, maximumLength: Int,
                completion: @escaping @Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void
            ) {
                if case .cancelled = state {
                    completion(nil, nil, true, NWError.posix(.ECANCELED))
                } else {
                    completion(Data(), nil, false, nil)
                }
            }
        }

        @Test("NetworkTransport.connect() fails immediately on an already-cancelled connection", .timeLimit(.minutes(2)))
        func testNetworkConnectAlreadyCancelledThrowsImmediately() async throws {
            let mock = MockNetworkConnection()
            mock.cancel()
            #expect(mock.state == .cancelled)

            // Use a long timeout to prove we fail from state inspection rather than waiting for ETIMEDOUT.
            let transport = NetworkTransport(mock, connectTimeout: .seconds(60))
            let result = await outcome(within: .seconds(30)) { try await transport.connect() }
            #expect(!result.didTimeOut)
            #expect(result.mcpError == .connectionClosed)
            await transport.disconnect()
        }

        @Test("NetworkTransport.connect() succeeds immediately on an already-ready connection", .timeLimit(.minutes(2)))
        func testNetworkConnectAlreadyReadySucceedsImmediately() async throws {
            let mock = MockNetworkConnection(startState: .preparing)
            mock.simulateReady()
            #expect(mock.state == .ready)

            let transport = NetworkTransport(mock, connectTimeout: .seconds(60))
            let result = await outcome(within: .seconds(30)) { try await transport.connect() }
            #expect(!result.didTimeOut)
            #expect(result.error == nil)
            await transport.disconnect()
        }

        @Test("NetworkTransport.connect() retries an already-failed connection without restarting it", .timeLimit(.minutes(2)))
        func testNetworkConnectAlreadyFailedRetriesWithReconnection() async throws {
            let first = InspectableNetworkConnection(initialState: .failed(.posix(.ECONNREFUSED)))
            #expect(first.state == .failed(.posix(.ECONNREFUSED)))

            let second = MockNetworkConnection(startState: .ready)
            let transport = NetworkTransport(
                first: first,
                makeConnection: { second },
                connectTimeout: .seconds(30),
                reconnection: .init(isEnabled: true, maximumAttempts: 2, multiplier: 1.0)
            )
            let result = await outcome(within: .seconds(30)) { try await transport.connect() }
            #expect(!result.didTimeOut)
            #expect(result.error == nil)
            #expect(first.startCallCount == 0)
            #expect(second.state == .ready)
            await transport.disconnect()
        }

        @Test("NetworkTransport.connect() does not restart an already-preparing or waiting connection", .timeLimit(.minutes(2)))
        func testNetworkConnectAlreadyPreparingOrWaitingDoesNotRestart() async throws {
            // 1. Already `.preparing`: wait for `.ready` without calling `start(queue:)`.
            let preparing = InspectableNetworkConnection(initialState: .preparing)
            let preparingTransport = NetworkTransport(preparing, connectTimeout: .seconds(60))
            let preparingTask = Task { try await preparingTransport.connect() }
            #expect(await eventually { await preparingTransport.wakeOnStop != nil })
            #expect(preparing.startCallCount == 0)
            preparing.transition(to: .ready)
            let preparingResult = await outcome(within: .seconds(30)) { try await preparingTask.value }
            #expect(!preparingResult.didTimeOut)
            #expect(preparingResult.error == nil)
            #expect(preparing.startCallCount == 0)
            await preparingTransport.disconnect()

            // 2. Already `.waiting`: wait for `.ready` without calling `start(queue:)`.
            let waiting = InspectableNetworkConnection(initialState: .waiting(.posix(.ENETDOWN)))
            let waitingTransport = NetworkTransport(waiting, connectTimeout: .seconds(60))
            let waitingTask = Task { try await waitingTransport.connect() }
            #expect(await eventually { await waitingTransport.wakeOnStop != nil })
            #expect(waiting.startCallCount == 0)
            waiting.transition(to: .ready)
            let waitingResult = await outcome(within: .seconds(30)) { try await waitingTask.value }
            #expect(!waitingResult.didTimeOut)
            #expect(waitingResult.error == nil)
            #expect(waiting.startCallCount == 0)
            await waitingTransport.disconnect()

            // 3. Already `.waiting` that times out preserves the initial waiting error without restarting.
            let waitingTimeout = InspectableNetworkConnection(initialState: .waiting(.posix(.ENETDOWN)))
            let timeoutTransport = NetworkTransport(waitingTimeout, connectTimeout: .milliseconds(50))
            let timeoutResult = await outcome(within: .seconds(30)) { try await timeoutTransport.connect() }
            #expect(!timeoutResult.didTimeOut)
            #expect(Self.isTransportError(timeoutResult.error, wrapping: .posix(.ENETDOWN)))
            #expect(waitingTimeout.startCallCount == 0)
            await timeoutTransport.disconnect()
        }

        @Test("Real already-cancelled NWConnection fails immediately without waiting for timeout", .timeLimit(.minutes(2)))
        func testRealCancelledNWConnectionFailsImmediately() async throws {
            let connection = NWConnection(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: 1)!,
                using: .tcp
            )
            let cancelled = AsyncStream<Void>.makeStream()
            connection.stateUpdateHandler = { state in
                if case .cancelled = state {
                    cancelled.continuation.yield()
                    cancelled.continuation.finish()
                }
            }
            connection.start(queue: DispatchQueue(label: "mcp.test.nw.precancel"))
            connection.cancel()
            for await _ in cancelled.stream {}
            #expect(connection.state == .cancelled)

            let transport = NetworkTransport(connection: connection, connectTimeout: .seconds(60))
            let result = await outcome(within: .seconds(30)) { try await transport.connect() }
            #expect(!result.didTimeOut)
            #expect(result.mcpError == .connectionClosed)
            await transport.disconnect()
        }

        @Test("disconnect() racing with .failed in attempt(until:) throws connectionClosed instead of NWError", .timeLimit(.minutes(2)))
        func testNetworkDisconnectRacingFailedInAttemptThrowsConnectionClosed() async throws {
            let mock = MockNetworkConnection(startState: .preparing, defersCancellation: true)
            let transport = NetworkTransport(
                mock, connectTimeout: .seconds(60), reconnection: .disabled)

            let connectTask = Task { try await transport.connect() }
            #expect(await eventually { await transport.wakeOnStop != nil && mock.state == .preparing })

            // Deliver `.failed` and mark `isStopping = true` in one actor turn so `attempt(until:)`
            // wakes on `case .failed` with `isStopping == true` (rather than `case .stopped`).
            await transport.deliverEventAndDisconnect(.state(.failed(.posix(.ECONNREFUSED))))

            let result = await outcome(within: .seconds(30)) { try await connectTask.value }
            #expect(!result.didTimeOut)
            #expect(result.mcpError == .connectionClosed)
        }

        @Test("disconnect() racing with .deadline in attempt(until:) throws connectionClosed instead of ETIMEDOUT", .timeLimit(.minutes(2)))
        func testNetworkDisconnectRacingDeadlineInAttemptThrowsConnectionClosed() async throws {
            let mock = MockNetworkConnection(startState: .preparing, defersCancellation: true)
            let transport = NetworkTransport(
                mock, connectTimeout: .seconds(60), reconnection: .disabled)

            let connectTask = Task { try await transport.connect() }
            #expect(await eventually { await transport.wakeOnStop != nil && mock.state == .preparing })

            // Deliver `.deadline` and mark `isStopping = true` in one actor turn so `attempt(until:)`
            // wakes on `case .deadline` with `isStopping == true` (rather than returning `.timedOut`).
            await transport.deliverEventAndDisconnect(.deadline)

            let result = await outcome(within: .seconds(30)) { try await connectTask.value }
            #expect(!result.didTimeOut)
            #expect(result.mcpError == .connectionClosed)
        }

        @Test("disconnect() racing with .deadline in backOff(_:until:) throws connectionClosed", .timeLimit(.minutes(2)))
        func testNetworkDisconnectRacingDeadlineInBackOffThrowsConnectionClosed() async throws {
            let mock = MockNetworkConnection(startState: .preparing, defersCancellation: true)
            let transport = NetworkTransport(
                mock, connectTimeout: .seconds(60), reconnection: .enabled)

            let backOffTask = Task {
                try await transport.backOff(.seconds(60), until: .now + .seconds(60))
            }
            #expect(await eventually { await transport.wakeOnStop != nil })

            // Deliver `.deadline` and mark `isStopping = true` in one actor turn so `backOff(_:until:)`
            // wakes on `case .deadline` with `isStopping == true` and throws `connectionClosed`
            // instead of returning normally (which would fall through to `giveUp`/ETIMEDOUT).
            await transport.deliverEventAndDisconnect(.deadline)

            let result = await outcome(within: .seconds(30)) { try await backOffTask.value }
            #expect(!result.didTimeOut)
            #expect(result.mcpError == .connectionClosed)
        }

        @Test("Pre-cancelled connect() on a .setup connection throws CancellationError without calling start(queue:)", .timeLimit(.minutes(2)))
        func testPreCancelledConnectOnSetupConnectionDoesNotCallStart() async throws {
            let mock = MockNetworkConnection(startState: .preparing)
            #expect(mock.state == .setup)
            let transport = NetworkTransport(
                mock, connectTimeout: .seconds(30), reconnection: .disabled)

            let cancelledConnect = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await transport.connect()
            }
            await #expect(throws: CancellationError.self) {
                try await cancelledConnect.value
            }
            #expect(mock.state == .setup)
        }

        @Test("Pre-cancelled connect() on a pre-failed connection throws CancellationError", .timeLimit(.minutes(2)))
        func testPreCancelledConnectOnPreFailedConnectionThrowsCancellationError() async throws {
            let mock = MockNetworkConnection(startState: .failed(NWError.posix(.ECONNREFUSED)))
            mock.start(queue: DispatchQueue(label: "test.prefailed"))
            let transport = NetworkTransport(
                mock, connectTimeout: .seconds(30), reconnection: .disabled)

            let cancelledConnect = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await transport.connect()
            }
            await #expect(throws: CancellationError.self) {
                try await cancelledConnect.value
            }
            #expect(mock.isCancelRequested)
        }

        @Test("Dropping a connected NetworkTransport during empty-read sleep deallocates, cancels connection, and finishes receive()", .timeLimit(.minutes(2)))
        func testDropDuringEmptyReadSleepReleasesAndFinishesReceive() async throws {
            let mock = MockNetworkConnection()
            weak var weakTransport: NetworkTransport?
            let stream: AsyncThrowingStream<Data, Swift.Error>
            let loop: Task<Void, Never>
            do {
                let transport = NetworkTransport(mock)
                weakTransport = transport
                stream = await transport.receive()
                try await transport.connect()
                loop = try #require(await transport.receiveLoopTask)
                // Wait until the receive loop has issued an empty read and entered `.sleepThenContinue`.
                #expect(await eventually(within: .seconds(30)) { mock.receiveCount > 0 })
            }

            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(weakTransport == nil)
            #expect(await eventually(within: .seconds(30)) { mock.isCancelRequested })

            let loopEnded = await outcome(within: .seconds(30)) { await loop.value }
            #expect(!loopEnded.didTimeOut)
            #expect(loopEnded.error == nil)
            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
        }

        @Test("Dropping a connected NetworkTransport while suspended in receive() deallocates, cancels connection, and finishes receive()", .timeLimit(.minutes(2)))
        func testDropDuringSuspendedReceiveReleasesAndFinishesReceive() async throws {
            let mock = MockNetworkConnection(defersCancellation: true)
            mock.holdReceivesUntilCancelled()
            weak var weakTransport: NetworkTransport?
            let stream: AsyncThrowingStream<Data, Swift.Error>
            let loop: Task<Void, Never>
            do {
                let transport = NetworkTransport(mock)
                weakTransport = transport
                stream = await transport.receive()
                try await transport.connect()
                loop = try #require(await transport.receiveLoopTask)
                // Wait until `readOutcome(from:)` is genuinely suspended in `connection.receive(...)`.
                #expect(await eventually(within: .seconds(30)) { mock.pendingReceiveCount == 1 })
            }

            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(weakTransport == nil, "NetworkTransport was retained across a suspended receive()")
            #expect(await eventually(within: .seconds(30)) { mock.isCancelRequested })

            let loopEnded = await outcome(within: .seconds(30)) { await loop.value }
            #expect(!loopEnded.didTimeOut)
            #expect(loopEnded.error == nil)
            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
        }

        @Test("Dropping a never-connected NetworkTransport leaves its unstarted connection uncancelled and finishes receive()", .timeLimit(.minutes(2)))
        func testDropUnconnectedTransportLeavesConnectionUncancelled() async throws {
            let mock = MockNetworkConnection()
            weak var weakTransport: NetworkTransport?
            let stream: AsyncThrowingStream<Data, Swift.Error>
            do {
                let transport = NetworkTransport(mock)
                weakTransport = transport
                stream = await transport.receive()
            }
            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(weakTransport == nil)
            #expect(!mock.isCancelRequested)
            #expect(mock.state == .setup)

            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
        }

        @Test("Dropping a NetworkTransport during reconnect backoff deallocates promptly without waiting for connectTimeout", .timeLimit(.minutes(2)))
        func testDropDuringReconnectBackoffReleasesPromptly() async throws {
            weak var weakTransport: NetworkTransport?
            let made: MadeConnections
            let stream: AsyncThrowingStream<Data, Swift.Error>
            let loop: Task<Void, Never>
            do {
                let (transport, connections) = Self.dialing(
                    { _ in [.ready] },
                    connectTimeout: .seconds(120),
                    reconnection: .init(
                        isEnabled: true,
                        maximumAttempts: 5,
                        initialDelay: .seconds(120),
                        maximumDelay: .seconds(120),
                        multiplier: 1.0))
                weakTransport = transport
                made = connections
                let first = try #require(made.latest)
                first.holdReceivesUntilCancelled()
                stream = await transport.receive()
                try await transport.connect()
                loop = try #require(await transport.receiveLoopTask)
                #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })
                // Trigger failure and wait until `runReconnect` actually enters the 60–120s backoff.
                first.simulateFailure(error: NWError.posix(.ECONNRESET))
                #expect(await eventually(within: .seconds(30)) { await transport.reconnectBackoffCount == 1 })
            }

            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(weakTransport == nil, "NetworkTransport was retained across reconnect backoff")
            #expect(made.count == 1, "Dropped transport should not dial a new connection")

            let loopEnded = await outcome(within: .seconds(30)) { await loop.value }
            #expect(!loopEnded.didTimeOut)
            #expect(loopEnded.error == nil)
            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
        }

        @Test("Dropping a NetworkTransport during reconnect dial cancels the dialing connection promptly", .timeLimit(.minutes(2)))
        func testDropDuringReconnectDialCancelsConnectionPromptly() async throws {
            weak var weakTransport: NetworkTransport?
            let made: MadeConnections
            let stream: AsyncThrowingStream<Data, Swift.Error>
            let loop: Task<Void, Never>
            do {
                let (transport, connections) = Self.dialing(
                    { index in index == 0 ? [.ready] : [.waiting(.posix(.ENETDOWN))] },
                    defersCancellation: true,
                    connectTimeout: .seconds(120),
                    reconnection: .init(
                        isEnabled: true,
                        maximumAttempts: 5,
                        initialDelay: .milliseconds(10),
                        maximumDelay: .milliseconds(10),
                        multiplier: 1.0))
                weakTransport = transport
                made = connections
                let first = try #require(made.latest)
                first.holdReceivesUntilCancelled()
                stream = await transport.receive()
                try await transport.connect()
                loop = try #require(await transport.receiveLoopTask)
                #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })
                first.simulateFailure(error: NWError.posix(.ECONNRESET))
                // Wait until the second connection has actually entered `.waiting`.
                #expect(
                    await eventually(within: .seconds(30)) {
                        made.count == 2 && made.latest?.state == .waiting(.posix(.ENETDOWN))
                    })
            }

            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(weakTransport == nil, "NetworkTransport was retained across reconnect dial")
            let dialing = try #require(made.latest)
            #expect(await eventually(within: .seconds(30)) { dialing.isCancelRequested })

            let loopEnded = await outcome(within: .seconds(30)) { await loop.value }
            #expect(!loopEnded.didTimeOut)
            #expect(loopEnded.error == nil)
            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
        }

        @Test("disconnect() during reconnect backoff stops reconnecting and closes cleanly", .timeLimit(.minutes(2)))
        func testDisconnectDuringReconnectBackoffStopsCleanly() async throws {
            let (transport, made) = Self.dialing(
                { _ in [.ready] },
                defersCancellation: true,
                connectTimeout: .seconds(120),
                reconnection: .init(
                    isEnabled: true,
                    maximumAttempts: 5,
                    initialDelay: .seconds(120),
                    maximumDelay: .seconds(120),
                    multiplier: 1.0))
            let first = try #require(made.latest)
            first.holdReceivesUntilCancelled()
            let stream = await transport.receive()
            try await transport.connect()
            let loop = try #require(await transport.receiveLoopTask)
            #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            #expect(await eventually(within: .seconds(30)) { await transport.reconnectBackoffCount == 1 })

            await transport.disconnect()

            let loopEnded = await outcome(within: .seconds(30)) { await loop.value }
            #expect(!loopEnded.didTimeOut)
            #expect(loopEnded.error == nil)
            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
            #expect(made.count == 1)

            await #expect(throws: MCPError.connectionClosed) {
                try await transport.connect()
            }
            await #expect(throws: MCPError.connectionClosed) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }
        }

        @Test("disconnect() during reconnect dial cancels the dialing connection and closes cleanly", .timeLimit(.minutes(2)))
        func testDisconnectDuringReconnectDialStopsCleanly() async throws {
            let (transport, made) = Self.dialing(
                { index in index == 0 ? [.ready] : [.waiting(.posix(.ENETDOWN))] },
                defersCancellation: true,
                connectTimeout: .seconds(120),
                reconnection: .init(
                    isEnabled: true,
                    maximumAttempts: 5,
                    initialDelay: .milliseconds(10),
                    maximumDelay: .milliseconds(10),
                    multiplier: 1.0))
            let first = try #require(made.latest)
            first.holdReceivesUntilCancelled()
            let stream = await transport.receive()
            try await transport.connect()
            let loop = try #require(await transport.receiveLoopTask)
            #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            #expect(
                await eventually(within: .seconds(30)) {
                    made.count == 2 && made.latest?.state == .waiting(.posix(.ENETDOWN))
                })
            let dialing = try #require(made.latest)

            await transport.disconnect()

            #expect(await eventually(within: .seconds(30)) { dialing.isCancelRequested })
            let loopEnded = await outcome(within: .seconds(30)) { await loop.value }
            #expect(!loopEnded.didTimeOut)
            #expect(loopEnded.error == nil)
            let streamEnded = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!streamEnded.didTimeOut)
            #expect(streamEnded.error == nil)
            #expect(made.count == 2)

            await #expect(throws: MCPError.connectionClosed) {
                try await transport.connect()
            }
            await #expect(throws: MCPError.connectionClosed) {
                try await transport.send(Data(#"{"k":"v"}"#.utf8))
            }
        }

        @Test("Reconnect initial backoff exhausting connectTimeout fails stream with initial error without dialing", .timeLimit(.minutes(2)))
        func testReconnectInitialBackoffExhaustsConnectTimeout() async throws {
            let (transport, made) = Self.dialing(
                { _ in [.ready] },
                connectTimeout: .milliseconds(40),
                reconnection: .init(
                    isEnabled: true,
                    maximumAttempts: 5,
                    initialDelay: .seconds(10),
                    maximumDelay: .seconds(10),
                    multiplier: 1.0))
            let first = try #require(made.latest)
            first.holdReceivesUntilCancelled()
            let stream = await transport.receive()
            try await transport.connect()
            #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            let ended = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!ended.didTimeOut)
            guard case .transportError(let underlying) = ended.mcpError else {
                Issue.record("Expected transportError wrapping ECONNRESET, got \(String(describing: ended.error))")
                return
            }
            #expect((underlying as? NWError) == .posix(.ECONNRESET))
            #expect(made.count == 1)
            await transport.disconnect()
        }

        @Test("Multi-attempt reconnect succeeds on second attempt and retry backoff timeout surfaces last dial error", .timeLimit(.minutes(2)))
        func testReconnectMultiAttemptSuccessAndRetryBackoffTimeout() async throws {
            // Case 1: first reconnect attempt fails, second attempt succeeds and delivers messages.
            do {
                let (transport, made) = Self.dialing(
                    { index in
                        switch index {
                        case 0: [.ready]
                        case 1: [.failed(.posix(.ECONNREFUSED))]
                        default: [.ready]
                        }
                    },
                    connectTimeout: .seconds(30),
                    reconnection: .init(
                        isEnabled: true,
                        maximumAttempts: 3,
                        initialDelay: .milliseconds(10),
                        maximumDelay: .milliseconds(20),
                        multiplier: 1.0))
                let first = try #require(made.latest)
                first.holdReceivesUntilCancelled()
                let stream = await transport.receive()
                var iterator = stream.makeAsyncIterator()
                try await transport.connect()
                #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

                first.simulateFailure(error: NWError.posix(.ECONNRESET))
                #expect(await eventually(within: .seconds(30)) { made.count == 3 })
                let third = try #require(made.latest)
                let expected = Data(#"{"jsonrpc":"2.0","id":2}"#.utf8)
                third.queueDataForReceiving(expected + Data("\n".utf8))

                let received = try await iterator.next()
                #expect(received == expected)
                await transport.disconnect()
            }

            // Case 2: reconnect dials fail and a subsequent retry backoff exhausts connectTimeout.
            // Keep connectTimeout well above the 1 ms initial backoff so concurrent CI scheduling
            // stalls cannot exhaust the budget before the first reconnect dial runs, while the
            // multiplied retry backoff (15-30 s) reliably hits connectTimeout.
            do {
                let (transport, made) = Self.dialing(
                    { index in index == 0 ? [.ready] : [.failed(.posix(.ECONNREFUSED))] },
                    connectTimeout: .seconds(1),
                    reconnection: .init(
                        isEnabled: true,
                        maximumAttempts: 5,
                        initialDelay: .milliseconds(1),
                        maximumDelay: .seconds(30),
                        multiplier: 100_000.0))
                let first = try #require(made.latest)
                first.holdReceivesUntilCancelled()
                let stream = await transport.receive()
                try await transport.connect()
                #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

                first.simulateFailure(error: NWError.posix(.ECONNRESET))
                let ended = await outcome(within: .seconds(30)) {
                    for try await _ in stream {}
                }
                #expect(!ended.didTimeOut)
                guard case .transportError(let underlying) = ended.mcpError else {
                    Issue.record("Expected transportError wrapping ECONNREFUSED, got \(String(describing: ended.error))")
                    return
                }
                #expect((underlying as? NWError) == .posix(.ECONNREFUSED))
                #expect(made.count >= 2 && made.count < 5)
                await transport.disconnect()
            }
        }

        @Test("Reconnect dial cancelled externally finishes receive stream with unwrapped connectionClosed", .timeLimit(.minutes(2)))
        func testReconnectDialCancelledPreservesConnectionClosed() async throws {
            let (transport, made) = Self.dialing(
                { index in index == 0 ? [.ready] : [.cancelled] },
                connectTimeout: .seconds(30),
                reconnection: .init(
                    isEnabled: true,
                    maximumAttempts: 3,
                    initialDelay: .milliseconds(10),
                    maximumDelay: .milliseconds(20),
                    multiplier: 1.0))
            let first = try #require(made.latest)
            first.holdReceivesUntilCancelled()
            let stream = await transport.receive()
            try await transport.connect()
            #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            let ended = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!ended.didTimeOut)
            #expect(ended.mcpError == .connectionClosed)
            #expect(made.count == 2)
            await transport.disconnect()
        }

        @Test("Reconnect dial timing out without waiting error falls back to ETIMEDOUT", .timeLimit(.minutes(2)))
        func testReconnectDialTimeoutWithoutWaitingErrorFallsBackToETIMEDOUT() async throws {
            // Use `initialDelay: .zero` so reconnect enters the dial immediately instead of
            // racing a short initial backoff sleep against `connectTimeout` under CI load.
            let (transport, made) = Self.dialing(
                { index in index == 0 ? [.ready] : [.preparing] },
                connectTimeout: .milliseconds(80),
                reconnection: .init(
                    isEnabled: true,
                    maximumAttempts: 3,
                    initialDelay: .zero,
                    maximumDelay: .zero,
                    multiplier: 1.0))
            let first = try #require(made.latest)
            first.holdReceivesUntilCancelled()
            let stream = await transport.receive()
            try await transport.connect()
            #expect(await eventually(within: .seconds(30)) { first.pendingReceiveCount == 1 })

            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            let ended = await outcome(within: .seconds(30)) {
                for try await _ in stream {}
            }
            #expect(!ended.didTimeOut)
            guard case .transportError(let underlying) = ended.mcpError else {
                Issue.record("Expected transportError wrapping ETIMEDOUT, got \(String(describing: ended.error))")
                return
            }
            #expect((underlying as? NWError) == .posix(.ETIMEDOUT))
            #expect(made.count == 2)
            #expect(await transport.reconnectBackoffCount == 0)
            await transport.disconnect()
        }

        @Test("Partial unterminated frame buffered before connection failure is discarded on reconnect", .timeLimit(.minutes(2)))
        func testPartialFrameDiscardedAcrossReconnect() async throws {
            let (transport, made) = Self.dialing(
                { _ in [.ready] },
                connectTimeout: .seconds(30),
                reconnection: .init(
                    isEnabled: true,
                    maximumAttempts: 3,
                    initialDelay: .milliseconds(10),
                    maximumDelay: .milliseconds(50),
                    multiplier: 1.0))
            try await transport.connect()
            let stream = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            let first = try #require(made.latest)
            first.queueDataForReceiving(Data("{\"stale\":".utf8))
            #expect(await eventually(within: .seconds(30)) { await transport.receiveBufferSpan > 0 })

            first.simulateFailure(error: NWError.posix(.ECONNRESET))
            #expect(await eventually(within: .seconds(30)) { made.count == 2 })
            let second = try #require(made.latest)
            let freshMessage = Data(#"{"jsonrpc":"2.0","id":1}"#.utf8)
            second.queueDataForReceiving(freshMessage + Data("\n".utf8))

            let received = try await iterator.next()
            #expect(received == freshMessage)
            await transport.disconnect()
        }

        /// The sizes of the messages a test received.
        private actor Messages {
            private(set) var values: [Int] = []
            func append(_ value: Int) { values.append(value) }
        }
    }

    private extension NetworkTransport {
        /// Yields `event` to the in-flight connect/backoff stream and runs `disconnect()` in the
        /// same actor turn, deterministically exercising `isStopping == true` on the woken branch.
        func deliverEventAndDisconnect(_ event: ConnectEvent) async {
            wakeOnStop?.yield(event)
            await disconnect()
        }
    }
#endif
