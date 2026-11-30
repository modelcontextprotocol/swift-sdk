import Foundation
import Logging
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
        private var dataToReceive: [Data] = []
        private var sentData: [Data] = []

        /// Send completions held until `completeHeldSends(error:)`, while `holdsSendCompletions`
        private var holdsSendCompletions = false
        private var heldSendCompletions: [@Sendable (NWError?) -> Void] = []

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

        /// The state `start()` moves to when the connection is neither cancelled nor failed.
        /// Default `.ready`; a non-ready state such as `.waiting` simulates an unreachable peer.
        private let startState: NWConnection.State

        /// Whether `cancel()` leaves `state` and the handler alone. The real NWConnection reports
        /// `.cancelled` later, on its queue, not inside `cancel()`.
        private let defersCancellation: Bool

        /// Whether `cancel()` has been called
        private var cancelRequested = false

        /// Initialize a mock connection
        init(startState: NWConnection.State = .ready, defersCancellation: Bool = false) {
            self.startState = startState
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
            updateState(error != nil ? state : startState)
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
            let (state, error, data, isLast): (NWConnection.State, Swift.Error?, Data?, Bool) =
                lock.withLock {
                    guard mockState != .cancelled, mockError == nil, !dataToReceive.isEmpty else {
                        return (mockState, mockError, nil, false)
                    }
                    let data = dataToReceive.removeFirst()
                    return (mockState, mockError, data, dataToReceive.isEmpty)
                }

            if state == .cancelled {
                completion(nil, nil, true, NWError.posix(POSIXErrorCode.ECANCELED))
                return
            }
            if let error {
                completion(nil, nil, false, error as? NWError)
                return
            }
            completion(data ?? Data(), nil, isLast, nil)
        }

        /// Cancel the connection
        func cancel() {
            lock.withLock { cancelRequested = true }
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

        /// Simulate a connection failure
        func simulateFailure(error: Swift.Error? = nil) {
            lock.withLock { mockError = error }
            if let nwError = error as? NWError {
                updateState(.failed(nwError))
            } else {
                updateState(.failed(NWError.posix(POSIXErrorCode(rawValue: 57)!)))
            }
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

        /// Queue data to be received
        func queueDataForReceiving(_ data: Data) {
            lock.withLock { dataToReceive.append(data) }
        }

        /// Queue a heartbeat message to be received
        func queueHeartbeat() {
            // Create a mock heartbeat message that matches the format
            let magicBytes: [UInt8] = [0xF0, 0x9F, 0x92, 0x93]  // Magic bytes for heartbeat
            var data = Data(magicBytes)
            let timestamp = UInt64(Date().timeIntervalSinceReferenceDate * 1000)
            withUnsafeBytes(of: timestamp) { buffer in
                data.append(contentsOf: buffer)
            }
            queueDataForReceiving(data)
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
    }

    @Suite("Network Transport Tests", .serialized)
    struct NetworkTransportTests {
        @Test("Heartbeat Creation And Parsing")
        func testHeartbeatCreationAndParsing() {
            // Create a heartbeat
            let heartbeat = NetworkTransport.Heartbeat()

            // Convert to data and back
            let data = heartbeat.data
            let parsed = NetworkTransport.Heartbeat.from(data: data)

            #expect(parsed != nil)

            // Time should be very close (within 1 second)
            if let parsed = parsed {
                let timeDifference = abs(parsed.timestamp.timeIntervalSince(heartbeat.timestamp))
                #expect(timeDifference < 1.0)
            }

            // Test invalid data
            let invalidData = Data([0x01, 0x02, 0x03])
            #expect(NetworkTransport.Heartbeat.from(data: invalidData) == nil)
            #expect(NetworkTransport.Heartbeat.isHeartbeat(invalidData) == false)
            #expect(NetworkTransport.Heartbeat.isHeartbeat(data) == true)
        }

        @Test("Reconnection Configuration")
        func testReconnectionConfiguration() {
            // Create custom config
            let config = NetworkTransport.ReconnectionConfiguration(
                enabled: true,
                maxAttempts: 3,
                backoffMultiplier: 2.0
            )

            #expect(config.enabled == true)
            #expect(config.maxAttempts == 3)
            #expect(config.backoffMultiplier == 2.0)

            // Test backoff delay calculation
            let firstDelay = config.backoffDelay(for: 1)
            let secondDelay = config.backoffDelay(for: 2)
            let thirdDelay = config.backoffDelay(for: 3)

            // Check delays are approximately correct (within 0.001)
            #expect(abs(firstDelay - 0.5) < 0.001)
            #expect(abs(secondDelay - 1.0) < 0.001)
            #expect(abs(thirdDelay - 2.0) < 0.001)

            // Test disabled config
            let disabledConfig = NetworkTransport.ReconnectionConfiguration.disabled
            #expect(disabledConfig.enabled == false)
        }

        @Test("Heartbeat Configuration")
        func testHeartbeatConfiguration() {
            // Create custom config
            let config = NetworkTransport.HeartbeatConfiguration(
                enabled: true,
                interval: 5.0
            )

            #expect(config.enabled == true)
            #expect(config.interval == 5.0)

            // Test default config
            let defaultConfig = NetworkTransport.HeartbeatConfiguration.default
            #expect(defaultConfig.enabled == true)
            #expect(defaultConfig.interval == 15.0)

            // Test disabled config
            let disabledConfig = NetworkTransport.HeartbeatConfiguration.disabled
            #expect(disabledConfig.enabled == false)
        }

        @Test("Connect Success")
        func testNetworkTransportConnectSuccess() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled  // Disable heartbeats for simplified testing
            )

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
                reconnectionConfig: .disabled  // Disable reconnection for this test
            )

            // Simulate failure before connecting
            mockConnection.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))
            
            do {
                try await transport.connect()
                Issue.record("Expected connect to throw an error")
            } catch let error as MCPError {
                // Expected failure
                #expect(error.localizedDescription.contains("Connection failed"))
            } catch let error as NWError {
                // Also accept NWError since it's the underlying error
                #expect((error as NSError).code == POSIXErrorCode.ECONNRESET.rawValue)
            } catch {
                Issue.record("Unexpected error type: \(type(of: error))")
            }

            await transport.disconnect()
        }

        @Test("Send Message")
        func testNetworkTransportSendMessage() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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
            #expect(result.mcpError == .internalError("Send error: \(error)"))

            await transport.disconnect()
        }

        @Test("A send pending when the transport is disconnected and released throws")
        func testPendingSendAfterTransportReleased() async throws {
            let mockConnection = MockNetworkConnection()
            weak var weakTransport: NetworkTransport?
            let sent: Task<Outcome<Void>, Never>

            do {
                let transport = NetworkTransport(
                    mockConnection,
                    heartbeatConfig: .disabled,
                    reconnectionConfig: .disabled
                )
                weakTransport = transport
                try await transport.connect()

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
            #expect(result.mcpError == .internalError("Send error: \(error)"))

            let deadline = ContinuousClock.now + .seconds(30)
            while weakTransport != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(weakTransport == nil, "Transport was not released")
        }

        @Test("Receive Message")
        func testNetworkTransportReceiveMessage() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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

        @Test("Heartbeat Send and Receive")
        func testNetworkTransportHeartbeat() async throws {
            let mockConnection = MockNetworkConnection()

            // Create transport with rapid heartbeats
            let heartbeatConfig = NetworkTransport.HeartbeatConfiguration(
                enabled: true,
                interval: 0.1  // Short interval for testing
            )

            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: heartbeatConfig
            )

            try await transport.connect()

            // The first heartbeat goes out after a 1 second delay
            let deadline = ContinuousClock.now + .seconds(30)
            while mockConnection.getSentData().isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }

            // Check if heartbeat was sent
            let sentData = mockConnection.getSentData()
            #expect(sentData.count >= 1, "No heartbeat was sent after \(sentData.count) attempts")

            if let firstSent = sentData.first {
                #expect(
                    NetworkTransport.Heartbeat.isHeartbeat(firstSent),
                    "Sent data is not a heartbeat")
            }

            // Queue a heartbeat to be received
            mockConnection.queueHeartbeat()

            // Wait for heartbeat processing
            try await Task.sleep(for: .milliseconds(100))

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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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
                let mockConnection = MockNetworkConnection()
                for chunk in chunks {
                    mockConnection.queueDataForReceiving(chunk)
                }
                let transport = NetworkTransport(
                    mockConnection,
                    heartbeatConfig: .disabled,
                    reconnectionConfig: .disabled
                )
                try await transport.connect()
                let received = try await receiveMessages(
                    messages.count, from: transport, timeout: .seconds(2))
                await transport.disconnect()

                #expect(received == messages, "reads of \(chunks.map(\.count)) bytes")
                if received != messages { break }
            }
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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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
                    let mockConnection = MockNetworkConnection()
                    for chunk in chunks {
                        mockConnection.queueDataForReceiving(chunk)
                    }
                    let transport = NetworkTransport(
                        mockConnection,
                        heartbeatConfig: .disabled,
                        reconnectionConfig: .disabled
                    )
                    try await transport.connect()
                    let received = try await receiveMessages(
                        2, from: transport, timeout: .seconds(2))
                    await transport.disconnect()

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

        @Test("Reconnection")
        func testNetworkTransportReconnection() async throws {
            let mockConnection = MockNetworkConnection()

            // Configure for quick reconnection
            let reconnectionConfig = NetworkTransport.ReconnectionConfiguration(
                enabled: true,
                maxAttempts: 2,
                backoffMultiplier: 1.0
            )

            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled,
                reconnectionConfig: reconnectionConfig
            )

            try await transport.connect()

            // Simulate connection failure during operation
            mockConnection.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))

            // Wait a bit to ensure failure is processed
            try await Task.sleep(for: .milliseconds(100))

            // Try to send message after failure - should trigger reconnection process
            let message = #"{"test":"reconnect"}"#.data(using: .utf8)!

            do {
                try await transport.send(message)
                Issue.record("Expected send to fail after connection lost")
            } catch {
                // Expected error
                #expect(error is MCPError, "Expected MCPError but got \(type(of: error))")
            }

            // Wait for potential reconnection attempt
            try await Task.sleep(for: .milliseconds(600))

            await transport.disconnect()
        }

        @Test("Receive failure with reconnection disabled cancels the connection")
        func testReceiveFailureWithReconnectionDisabledCancelsConnection() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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

        @Test("Multiple Messages")
        func testNetworkTransportMultipleMessages() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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

        @Test("Reconnection Backoff")
        func testReconnectionBackoff() async throws {
            let mockConnection = MockNetworkConnection()
            let startTime = Date()

            // Configure for quick reconnection with known backoff
            let reconnectionConfig = NetworkTransport.ReconnectionConfiguration(
                enabled: true,
                maxAttempts: 3,
                backoffMultiplier: 2.0
            )

            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled,
                reconnectionConfig: reconnectionConfig
            )

            try await transport.connect()

            // Simulate failure
            mockConnection.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))

            // Wait for reconnection attempts
            try await Task.sleep(for: .seconds(4))

            let endTime = Date()
            let duration = endTime.timeIntervalSince(startTime)

            // Verify we had enough time for reconnection attempts
            #expect(duration >= 3.5)  // Should have time for 3 attempts with backoff

            await transport.disconnect()
        }

        @Test("connect() retries on a fresh connection instead of restarting the cancelled one")
        func testConnectRetriesOnFreshConnection() async throws {
            // The first connection cannot reach its peer; the fresh one the retry dials can.
            let made = MadeConnections()
            let first = MockNetworkConnection(startState: .waiting(.posix(.ECONNREFUSED)))
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection()
                    made.add(connection)
                    return connection
                },
                heartbeatConfig: .disabled,
                reconnectionConfig: .init(enabled: true, maxAttempts: 2, backoffMultiplier: 1.0)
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

        @Test("connect() to an unreachable endpoint fails within the retry budget instead of hanging")
        func testNetworkTransportConnectUnreachable() async throws {
            // Nothing listens on the discard port, so the connection never reaches .ready.
            let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
            let transport = NetworkTransport(
                connection: connection,
                heartbeatConfig: .disabled,
                reconnectionConfig: .init(enabled: true, maxAttempts: 2, backoffMultiplier: 1.0)
            )

            let result = await outcome(within: .seconds(20)) {
                try await transport.connect()
            }
            #expect(!result.didTimeOut, "connect() must not hang")
            #expect(result.error != nil, "connect() should throw when the peer is unreachable")

            await transport.disconnect()
        }

        @Test("connect() after a failed connect() dials fresh instead of hanging on the cancelled one")
        func testConnectAfterFailedConnectDialsFresh() async throws {
            // Every connection stays .waiting, so each connect() fails and cancels its connection.
            // Like NWConnection, the mocks do not report .cancelled from cancel() itself, so the
            // transport cannot learn from `state` that the connection was cancelled.
            let made = MadeConnections()
            let first = MockNetworkConnection(
                startState: .waiting(.posix(.ECONNREFUSED)), defersCancellation: true)
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection(
                        startState: .waiting(.posix(.ECONNREFUSED)), defersCancellation: true)
                    made.add(connection)
                    return connection
                },
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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
            // Every connection stays .waiting, so connect() spends its time in the backoff between
            // attempts, with a budget far longer than the test's bound.
            let made = MadeConnections()
            let first = MockNetworkConnection(startState: .waiting(.posix(.ECONNREFUSED)))
            made.add(first)
            let transport = NetworkTransport(
                first: first,
                makeConnection: {
                    let connection = MockNetworkConnection(startState: .waiting(.posix(.ECONNREFUSED)))
                    made.add(connection)
                    return connection
                },
                heartbeatConfig: .disabled,
                reconnectionConfig: .init(enabled: true, maxAttempts: 50, backoffMultiplier: 2.0)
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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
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

        @Test("connect() after disconnect() on a transport that never connected dials fresh")
        func testConnectAfterDisconnectBeforeConnect() async throws {
            // disconnect() cancels the connection even though it was never started, and a
            // cancelled connection cannot be started. The deferring mocks report no .cancelled,
            // like NWConnection right after cancel().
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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
            )

            await transport.disconnect()
            #expect(first.isCancelRequested)

            let result = await outcome(within: .seconds(10)) { try await transport.connect() }
            #expect(!result.didTimeOut, "connect() hung on the connection disconnect() cancelled")
            #expect(result.error == nil, "connect() should succeed on a fresh connection")
            #expect(made.count == 2)
            try await transport.send(Data(#"{"k":"v"}"#.utf8))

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
                heartbeatConfig: .disabled,
                reconnectionConfig: .disabled
            )

            let firstConnect = Task {
                await outcome(within: .seconds(10)) { try await transport.connect() }
            }
            #expect(await eventually { first.state == .preparing })

            // The second call must not cancel the connection the first is waiting on and dial
            // another, which would leave the two cancelling each other's attempts.
            let secondConnect = await outcome(within: .seconds(5)) { try await transport.connect() }
            #expect(!secondConnect.didTimeOut, "second connect() replaced the connection and hung")
            #expect(secondConnect.mcpError != nil, "second connect() should throw")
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

        @Test("Heartbeat Failure Handling")
        func testHeartbeatFailureHandling() async throws {
            let mockConnection = MockNetworkConnection()

            // Create transport with rapid heartbeats
            let heartbeatConfig = NetworkTransport.HeartbeatConfiguration(
                enabled: true,
                interval: 0.1
            )

            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: heartbeatConfig
            )

            try await transport.connect()

            // Wait for initial heartbeat
            let heartbeatDeadline = ContinuousClock.now + .seconds(30)
            while mockConnection.getSentData().isEmpty && ContinuousClock.now < heartbeatDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(mockConnection.getSentData().count >= 1)

            // Simulate failure during heartbeat
            mockConnection.simulateFailure(error: NWError.posix(POSIXErrorCode.ECONNRESET))

            // The transport should react to the failure by cancelling the
            // connection before it tries to reconnect
            let deadline = ContinuousClock.now + .seconds(30)
            while mockConnection.state != .cancelled && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(mockConnection.state == .cancelled)

            // Once the connection is lost, the transport should stop sending heartbeats.
            // A failed heartbeat retries after 2 seconds, so wait longer than that.
            let heartbeatsSent = mockConnection.getSentData().count
            try await Task.sleep(for: .seconds(2.5))
            #expect(mockConnection.getSentData().count == heartbeatsSent)

            await transport.disconnect()
        }

        @Test("Heartbeats stop when empty reads reveal a failed connection")
        func testHeartbeatsStopAfterEmptyReadFailure() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .init(enabled: true, interval: 0.1)
            )

            try await transport.connect()
            mockConnection.simulateFailure()

            let deadline = ContinuousClock.now + .seconds(30)
            while mockConnection.state != .cancelled && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(mockConnection.state == .cancelled)

            await #expect(throws: MCPError.self) {
                try await transport.send(Data())
            }

            let heartbeatsSent = mockConnection.getSentData().count
            try await Task.sleep(for: .seconds(2.5))
            #expect(mockConnection.getSentData().count == heartbeatsSent)

            await transport.disconnect()
        }

        @Test("Resource Cleanup")
        func testResourceCleanup() async throws {
            weak var weakConnection: MockNetworkConnection?

            do {
                let mockConnection = MockNetworkConnection()
                weakConnection = mockConnection

                // Create and use transport in a separate scope
                let transport = NetworkTransport(
                    mockConnection,
                    heartbeatConfig: .disabled
                )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled
            )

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

        @Test("With unlimited buffers a message longer than 16 MiB is delivered")
        func testUnlimitedBuffersDeliverLongerMessage() async throws {
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled,
                bufferConfig: .unlimited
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

        @Test("A buffer size larger than 16 MiB raises the message limit to that size")
        func testLargerBufferRaisesMessageLimit() async throws {
            let bufferSize = 20 << 20
            let mockConnection = MockNetworkConnection()
            let transport = NetworkTransport(
                mockConnection,
                heartbeatConfig: .disabled,
                bufferConfig: .init(maxReceiveBufferSize: bufferSize)
            )

            // A message longer than 16 MiB but within the buffer size arrives; one longer than
            // the buffer size ends the stream.
            let delivered = NetworkTransport.maxMessageLength + 1
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "a"), count: delivered))
            mockConnection.queueDataForReceiving(Data("\n".utf8))
            mockConnection.queueDataForReceiving(Data(repeating: UInt8(ascii: "b"), count: bufferSize + 1))

            try await transport.connect()
            let stream = await transport.receive()
            let sizes = Messages()
            let result = await outcome(within: .seconds(30)) {
                for try await message in stream { await sizes.append(message.count) }
            }
            let receivedSizes = await sizes.values

            #expect(receivedSizes == [delivered])
            #expect(result.mcpError == .internalError(NetworkTransport.messageTooLong(limit: bufferSize)))
            #expect(mockConnection.state == .cancelled)
            await transport.disconnect()
        }

        /// The sizes of the messages a test received.
        private actor Messages {
            private(set) var values: [Int] = []
            func append(_ value: Int) { values.append(value) }
        }
    }
#endif
