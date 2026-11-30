import Foundation
import Logging

#if canImport(Network)
    import Network

    /// Protocol that abstracts the Network.NWConnection functionality needed for NetworkTransport
    @preconcurrency protocol NetworkConnectionProtocol {
        var state: NWConnection.State { get }
        var stateUpdateHandler: ((@Sendable (NWConnection.State) -> Void))? { get set }

        func start(queue: DispatchQueue)
        func cancel()
        func send(
            content: Data?, contentContext: NWConnection.ContentContext, isComplete: Bool,
            completion: NWConnection.SendCompletion)
        func receive(
            minimumIncompleteLength: Int, maximumLength: Int,
            completion: @escaping @Sendable (
                Data?, NWConnection.ContentContext?, Bool, NWError?
            ) -> Void)
    }

    /// Extension to conform NWConnection to internal NetworkConnectionProtocol
    extension NWConnection: NetworkConnectionProtocol {}

    /// An implementation of a custom MCP transport using Apple's Network framework.
    ///
    /// This transport allows MCP clients and servers to communicate over TCP/UDP connections
    /// using Apple's Network framework.
    ///
    /// A received message longer than 16 MiB, or than
    /// ``BufferConfiguration/maxReceiveBufferSize`` when that is larger, ends the receive stream
    /// with `internalError` and cancels the connection. With ``BufferConfiguration/unlimited``
    /// a message has no limit.
    ///
    /// - Important: This transport is available exclusively on Apple platforms
    ///   (macOS, iOS, watchOS, tvOS, visionOS) as it depends on the Network framework.
    ///
    /// ## Example Usage
    ///
    /// ```swift
    /// import MCP
    /// import Network
    ///
    /// // Create a TCP connection to a server
    /// let connection = NWConnection(
    ///     host: NWEndpoint.Host("localhost"),
    ///     port: NWEndpoint.Port(8080)!,
    ///     using: .tcp
    /// )
    ///
    /// // Initialize the transport with the connection
    /// let transport = NetworkTransport(connection: connection)
    ///
    /// // For messages longer than 16 MiB (e.g., images), configure unlimited buffer size
    /// let largeBufferTransport = NetworkTransport(
    ///     connection: connection,
    ///     bufferConfig: .unlimited
    /// )
    ///
    /// // Use the transport with an MCP client
    /// let client = Client(name: "MyApp", version: "1.0.0")
    /// try await client.connect(transport: transport)
    /// ```
    public actor NetworkTransport: Transport {
        /// Represents a heartbeat message for connection health monitoring.
        public struct Heartbeat: RawRepresentable, Hashable, Sendable {
            /// Magic bytes used to identify a heartbeat message.
            private static let magicBytes: [UInt8] = [0xF0, 0x9F, 0x92, 0x93]

            /// The timestamp of when the heartbeat was created.
            public let timestamp: Date

            /// Creates a new heartbeat with the current timestamp.
            public init() {
                self.timestamp = Date()
            }

            /// Creates a heartbeat with a specific timestamp.
            ///
            /// - Parameter timestamp: The timestamp for the heartbeat.
            public init(timestamp: Date) {
                self.timestamp = timestamp
            }

            // MARK: - RawRepresentable

            public typealias RawValue = [UInt8]

            /// Creates a heartbeat from its raw representation.
            ///
            /// - Parameter rawValue: The raw bytes of the heartbeat message.
            /// - Returns: A heartbeat if the raw value is valid, nil otherwise.
            public init?(rawValue: [UInt8]) {
                // Check if the data has the correct format (magic bytes + timestamp)
                guard rawValue.count >= Self.encodedLength,
                    rawValue.prefix(Self.magicBytes.count).elementsEqual(Self.magicBytes)
                else {
                    return nil
                }

                // Extract the timestamp
                let timestampData = Data(rawValue[Self.magicBytes.count..<Self.encodedLength])
                let timestamp = timestampData.withUnsafeBytes {
                    $0.load(as: UInt64.self)
                }

                self.timestamp = Date(
                    timeIntervalSinceReferenceDate: TimeInterval(timestamp) / 1000.0)
            }

            /// Converts the heartbeat to its raw representation.
            public var rawValue: [UInt8] {
                var result = Data(Self.magicBytes)

                // Add timestamp (milliseconds since reference date)
                let timestamp = UInt64(self.timestamp.timeIntervalSinceReferenceDate * 1000)
                withUnsafeBytes(of: timestamp) { buffer in
                    result.append(contentsOf: buffer)
                }

                return Array(result)
            }

            /// Converts the heartbeat to Data.
            public var data: Data {
                return Data(self.rawValue)
            }

            /// Checks if the given data represents a heartbeat message.
            ///
            /// - Parameter data: The data to check.
            /// - Returns: true if the data is a heartbeat message, false otherwise.
            public static func isHeartbeat(_ data: Data) -> Bool {
                guard data.count >= Self.magicBytes.count else {
                    return false
                }

                return data.prefix(Self.magicBytes.count).elementsEqual(Self.magicBytes)
            }

            /// Attempts to parse a heartbeat from the given data.
            ///
            /// - Parameter data: The data to parse.
            /// - Returns: A heartbeat if the data is valid, nil otherwise.
            public static func from(data: Data) -> Heartbeat? {
                guard data.count >= Self.encodedLength else {
                    return nil
                }

                return Heartbeat(rawValue: Array(data))
            }

            /// The size of a heartbeat on the wire: the magic bytes and the timestamp.
            static let encodedLength = magicBytes.count + MemoryLayout<UInt64>.size

            /// Whether `data` starts with the magic bytes, or with as many of them as it holds.
            static func mayStart(_ data: Data) -> Bool {
                data.prefix(magicBytes.count).elementsEqual(magicBytes.prefix(data.count))
            }

            /// Whether `data` starts with a whole heartbeat: the magic bytes and a timestamp
            /// whose two high bytes are zero, as for every date before the year 10000.
            ///
            /// The timestamp check keeps a line that starts with the magic bytes and is shorter
            /// than a heartbeat from swallowing the start of the message after it, because JSON
            /// text has no zero bytes. Such a line comes only from a peer that sends something
            /// other than JSON-RPC messages, and if a heartbeat follows it instead of a message,
            /// the check can still pass.
            static func isAtStart(of data: Data) -> Bool {
                guard data.count >= encodedLength, data.starts(with: magicBytes) else {
                    return false
                }
                let milliseconds = data.dropFirst(magicBytes.count)
                    .withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
                return milliseconds >> 48 == 0
            }
        }

        /// Configuration for heartbeat behavior.
        public struct HeartbeatConfiguration: Hashable, Sendable {
            /// Whether heartbeats are enabled.
            public let enabled: Bool
            /// Interval between heartbeats in seconds.
            public let interval: TimeInterval

            /// Creates a new heartbeat configuration.
            ///
            /// - Parameters:
            ///   - enabled: Whether heartbeats are enabled (default: true)
            ///   - interval: Interval in seconds between heartbeats (default: 15.0)
            public init(enabled: Bool = true, interval: TimeInterval = 15.0) {
                self.enabled = enabled
                self.interval = interval
            }

            /// Default heartbeat configuration.
            public static let `default` = HeartbeatConfiguration()

            /// Configuration with heartbeats disabled.
            public static let disabled = HeartbeatConfiguration(enabled: false)
        }

        /// Configuration for connection retry behavior.
        public struct ReconnectionConfiguration: Hashable, Sendable {
            /// Whether the transport should attempt to reconnect on failure.
            public let enabled: Bool
            /// Maximum number of reconnection attempts.
            public let maxAttempts: Int
            /// Multiplier for exponential backoff on reconnect.
            public let backoffMultiplier: Double

            /// Creates a new reconnection configuration.
            ///
            /// - Parameters:
            ///   - enabled: Whether reconnection should be attempted on failure (default: true)
            ///   - maxAttempts: Maximum number of reconnection attempts (default: 5)
            ///   - backoffMultiplier: Multiplier for exponential backoff on reconnect (default: 1.5)
            public init(
                enabled: Bool = true,
                maxAttempts: Int = 5,
                backoffMultiplier: Double = 1.5
            ) {
                self.enabled = enabled
                self.maxAttempts = maxAttempts
                self.backoffMultiplier = backoffMultiplier
            }

            /// Default reconnection configuration.
            public static let `default` = ReconnectionConfiguration()

            /// Configuration with reconnection disabled.
            public static let disabled = ReconnectionConfiguration(enabled: false)

            /// Calculates the backoff delay for a given attempt number.
            ///
            /// - Parameter attempt: The current attempt number (1-based)
            /// - Returns: The delay in seconds before the next attempt
            public func backoffDelay(for attempt: Int) -> TimeInterval {
                let baseDelay = 0.5  // 500ms
                return baseDelay * pow(backoffMultiplier, Double(attempt - 1))
            }
        }

        /// Configuration for buffer behavior.
        public struct BufferConfiguration: Hashable, Sendable {
            /// Maximum buffer size for receiving data chunks.
            /// Set to nil for unlimited (uses system default). A received message may be as long
            /// as 16 MiB or this size, whichever is larger; a longer one ends the receive stream.
            /// With nil, a message has no limit.
            public let maxReceiveBufferSize: Int?

            /// Creates a new buffer configuration.
            ///
            /// - Parameter maxReceiveBufferSize: Maximum buffer size in bytes (default: 10MB, nil for unlimited).
            ///   A received message may be as long as 16 MiB or this size, whichever is larger.
            public init(maxReceiveBufferSize: Int? = 10 * 1024 * 1024) {
                self.maxReceiveBufferSize = maxReceiveBufferSize
            }

            /// Default buffer configuration with 10MB limit.
            public static let `default` = BufferConfiguration()

            /// Configuration with no buffer size limit, and no limit on the length of a
            /// received message.
            public static let unlimited = BufferConfiguration(maxReceiveBufferSize: nil)
        }

        // State tracking
        private var isConnected = false
        private var isStopping = false
        private var reconnectAttempt = 0
        private var heartbeatTask: Task<Void, Never>?
        private var lastHeartbeatTime: Date?
        private let messageStream: AsyncThrowingStream<Data, Swift.Error>
        private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
        /// The bytes the receive buffer's storage spans after the last read was parsed: the
        /// unparsed remainder, plus any consumed prefix still held. Tests check it stays bounded.
        private(set) var receiveBufferSpan = 0
        /// The bytes the receive loop has searched for a newline. Tests check that a message
        /// received in many pieces is searched once, not again with each read.
        private(set) var searchedByteCount = 0

        /// The most bytes a received message may hold, unless the buffer configuration allows
        /// more: the limit of one SSE line in `HTTPClientTransport`. A longer message ends the
        /// receive stream.
        static let maxMessageLength = ServerSentEventParser.maxLineLength

        /// The error of a received message longer than `limit` bytes.
        static func messageTooLong(limit: Int) -> String {
            limit == maxMessageLength
                ? "Message longer than 16 MiB" : "Message longer than \(limit) bytes"
        }

        // Connection is marked nonisolated(unsafe) to allow access from closures
        private nonisolated(unsafe) var connection: NetworkConnectionProtocol
        // Whether `connection` has been started or cancelled. Such a connection is never reused,
        // because a cancelled NWConnection cannot be restarted. Tracked here because
        // `connection.state` reports `.cancelled` only once the platform delivers it on the
        // connection's queue, not when `cancel()` returns.
        private var connectionUsed = false
        // Whether a connect() is running, so a second one cannot replace its connection.
        private var isConnecting = false

        // Builds a fresh connection for each connection attempt after the first. A cancelled
        // NWConnection cannot be restarted, so a retry uses a new connection to the same endpoint.
        private let makeConnection: () -> NetworkConnectionProtocol

        /// Logger instance for transport-related events
        public nonisolated let logger: Logger

        // Configuration
        private let heartbeatConfig: HeartbeatConfiguration
        private let reconnectionConfig: ReconnectionConfiguration
        private let bufferConfig: BufferConfiguration

        /// Creates a new NetworkTransport with the specified NWConnection
        ///
        /// `connect()` uses `connection` for its first attempt. Each later attempt dials a fresh
        /// connection to `connection.endpoint` with the same parameters, so retries are meant for
        /// outbound (client) connections; a connection accepted from an `NWListener` cannot be
        /// rebuilt this way.
        ///
        /// - Parameters:
        ///   - connection: The NWConnection to use for communication
        ///   - logger: Optional logger instance for transport events
        ///   - reconnectionConfig: Configuration for reconnection behavior (default: .default)
        ///   - heartbeatConfig: Configuration for heartbeat behavior (default: .default)
        ///   - bufferConfig: Configuration for buffer behavior (default: .default)
        public init(
            connection: NWConnection,
            logger: Logger? = nil,
            heartbeatConfig: HeartbeatConfiguration = .default,
            reconnectionConfig: ReconnectionConfiguration = .default,
            bufferConfig: BufferConfiguration = .default
        ) {
            // Capture the endpoint and parameters so a retry can build a fresh connection rather
            // than restart the cancelled one, which the platform does not allow.
            let endpoint = connection.endpoint
            let parameters = connection.parameters
            self.init(
                first: connection,
                makeConnection: { NWConnection(to: endpoint, using: parameters) },
                logger: logger,
                heartbeatConfig: heartbeatConfig,
                reconnectionConfig: reconnectionConfig,
                bufferConfig: bufferConfig
            )
        }

        init(
            _ connection: NetworkConnectionProtocol,
            logger: Logger? = nil,
            heartbeatConfig: HeartbeatConfiguration = .default,
            reconnectionConfig: ReconnectionConfiguration = .default,
            bufferConfig: BufferConfiguration = .default
        ) {
            self.init(
                first: connection,
                makeConnection: { connection },
                logger: logger,
                heartbeatConfig: heartbeatConfig,
                reconnectionConfig: reconnectionConfig,
                bufferConfig: bufferConfig
            )
        }

        /// Designated initializer. `makeConnection` builds a fresh connection for each
        /// connection attempt after the first.
        init(
            first connection: NetworkConnectionProtocol,
            makeConnection: @escaping () -> NetworkConnectionProtocol,
            logger: Logger? = nil,
            heartbeatConfig: HeartbeatConfiguration = .default,
            reconnectionConfig: ReconnectionConfiguration = .default,
            bufferConfig: BufferConfiguration = .default
        ) {
            self.connection = connection
            self.makeConnection = makeConnection
            self.logger =
                logger
                ?? Logger(
                    label: "mcp.transport.network",
                    factory: { _ in SwiftLogNoOpLogHandler() }
                )
            self.reconnectionConfig = reconnectionConfig
            self.heartbeatConfig = heartbeatConfig
            self.bufferConfig = bufferConfig

            // Create message stream
            var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
            self.messageStream = AsyncThrowingStream { continuation = $0 }
            self.messageContinuation = continuation
        }

        /// Establishes connection with the transport
        ///
        /// This initiates the NWConnection and waits for it to become ready.
        /// Once the connection is established, it starts the message receiving loop.
        ///
        /// - Throws: Error if the connection fails to establish, or if another `connect()` is
        ///   still in progress
        public func connect() async throws {
            guard !isConnected else { return }
            // A second connect() while one is dialing would cancel and replace the connection the
            // first is waiting on, and the two would go on cancelling each other's attempts.
            guard !isConnecting else {
                throw MCPError.internalError("connect() already in progress")
            }
            isConnecting = true
            defer { isConnecting = false }

            // Reset state for fresh connection
            isStopping = false
            reconnectAttempt = 0

            // A connection that was started or cancelled cannot be started again, so dial a fresh
            // one before the first attempt, otherwise attemptConnection() would wait on a stream
            // that never yields. cancel() repeats harmlessly if it already ran.
            if connectionUsed {
                connection.cancel()
                replaceConnection()
            }

            // Retry loop with exponential backoff
            while !isConnected && reconnectAttempt <= reconnectionConfig.maxAttempts {
                do {
                    try await attemptConnection()
                    return  // Success
                } catch {
                    guard !isStopping,
                          reconnectionConfig.enabled,
                          reconnectAttempt < reconnectionConfig.maxAttempts
                    else {
                        // Give up: release the current connection so the socket does not leak.
                        connection.cancel()
                        throw error
                    }

                    // Schedule retry with backoff
                    reconnectAttempt += 1
                    let delay = reconnectionConfig.backoffDelay(for: reconnectAttempt)
                    logger.debug(
                        "Attempting reconnection (\(reconnectAttempt)/\(reconnectionConfig.maxAttempts))..."
                    )

                    // A cancelled connection cannot be restarted, so retry on a fresh one. Cancel
                    // before the backoff, so a sleep cancelled by the task cannot leak the started
                    // connection, and the failed connection does not keep dialing during the wait.
                    connection.cancel()
                    try await Task.sleep(for: .seconds(delay))
                    // disconnect() may have run during the backoff; do not dial after it, or the
                    // fresh connection would outlive the disconnect with nothing able to release it.
                    guard !isStopping else { throw MCPError.connectionClosed }
                    replaceConnection()
                }
            }

            connection.cancel()
            throw MCPError.internalError("Failed to connect after \(reconnectAttempt) attempts")
        }

        /// Replaces `connection` with a fresh one that has not been started.
        private func replaceConnection() {
            connection = makeConnection()
            connectionUsed = false
        }

        /// Attempts a single connection
        ///
        /// Creates a stream for connection state changes and waits for a terminal state.
        ///
        /// - Throws: Error if the connection fails
        private func attemptConnection() async throws {
            let stateStream = AsyncStream<NWConnection.State> { continuation in
                connection.stateUpdateHandler = { state in
                    continuation.yield(state)
                    switch state {
                    case .ready, .failed, .cancelled:
                        continuation.finish()
                    default:
                        break
                    }
                }
            }

            connection.start(queue: .main)
            connectionUsed = true

            // Clear the handler on the actor's executor once the stream is exhausted,
            // regardless of whether the function returns normally or throws.
            defer { connection.stateUpdateHandler = nil }

            // Process states until terminal state
            for await state in stateStream {
                switch state {
                case .ready:
                    // A disconnect() can run while a .ready is already buffered in the stream (the
                    // handler fires on .main), and the task can be cancelled; in either case do not
                    // mark the transport connected.
                    guard !isStopping, !Task.isCancelled else {
                        connection.cancel()
                        throw MCPError.connectionClosed
                    }
                    await handleConnectionReady()
                    return  // Success - exits loop and stream

                case .failed(let error):
                    logger.error("Connection failed: \(error)")
                    throw error  // Exits loop and stream

                case .cancelled:
                    logger.warning("Connection cancelled")
                    throw MCPError.internalError("Connection cancelled")

                case .waiting(let error):
                    // A connection that cannot reach its endpoint stays in .waiting indefinitely,
                    // so treat it as a failed attempt. The retry loop then dials a fresh
                    // connection with backoff and honours maxAttempts, and connect() no longer
                    // blocks forever on an unreachable peer.
                    logger.debug("Connection waiting: \(error)")
                    throw error

                case .preparing:
                    logger.debug("Connection preparing...")

                case .setup:
                    logger.debug("Connection setup...")

                @unknown default:
                    logger.warning("Unknown connection state")
                }
            }

            // The stream ended without a terminal state, which happens only when the task is
            // cancelled while awaiting. Release the connection and throw rather than returning a
            // false success with isConnected == false and no receive loop.
            connection.cancel()
            throw CancellationError()
        }

        /// Handles when the connection reaches the ready state
        private func handleConnectionReady() async {
            isConnected = true
            reconnectAttempt = 0
            logger.debug("Network transport connected successfully")

            // Start the receive loop after connection is established
            Task { await self.receiveLoop() }

            // Start heartbeat task if enabled
            if heartbeatConfig.enabled {
                startHeartbeat()
            }
        }

        /// Starts a task to periodically send heartbeats to check connection health
        private func startHeartbeat() {
            // Cancel any existing heartbeat task
            heartbeatTask?.cancel()

            // Start a new heartbeat task
            heartbeatTask = Task { [weak self] in
                guard let self = self else { return }

                // Initial delay before starting heartbeats
                try? await Task.sleep(for: .seconds(1))

                while !Task.isCancelled {
                    do {
                        // Check actor-isolated properties first
                        let isStopping = await self.isStopping
                        let isConnected = await self.isConnected

                        guard !isStopping && isConnected else { break }

                        try await self.sendHeartbeat()
                        try await Task.sleep(for: .seconds(self.heartbeatConfig.interval))
                    } catch {
                        // If heartbeat fails, log and retry after a shorter interval
                        self.logger.warning("Heartbeat failed: \(error)")
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
            }
        }

        /// Sends a heartbeat message to verify connection health
        private func sendHeartbeat() async throws {
            guard isConnected && !isStopping else { return }

            // Try to send the heartbeat (without the newline delimiter used for normal messages)
            try await withCheckedThrowingContinuation {
                [weak self] (continuation: CheckedContinuation<Void, Swift.Error>) in
                guard let self = self else {
                    continuation.resume(throwing: MCPError.internalError("Transport deallocated"))
                    return
                }

                connection.send(
                    content: Heartbeat().data,
                    contentContext: .defaultMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] error in
                        if let error = error {
                            continuation.resume(throwing: error)
                        } else {
                            Task { [weak self] in
                                await self?.setLastHeartbeatTime(Date())
                            }
                            continuation.resume()
                        }
                    })
            }

            logger.trace("Heartbeat sent")
        }


        /// Disconnects from the transport
        ///
        /// This cancels the NWConnection, finalizes the message stream,
        /// and releases associated resources.
        public func disconnect() async {
            // Guard on isStopping, not isConnected, so a disconnect while connect() is still
            // dialing (when isConnected is false) stops it and releases the socket.
            guard !isStopping else { return }

            // Mark as stopping to prevent reconnection attempts during disconnect
            isStopping = true
            isConnected = false

            // Cancel heartbeat task if it exists
            heartbeatTask?.cancel()
            heartbeatTask = nil

            connection.cancel()
            // The connection may never have been started, but once cancelled it cannot be, so the
            // next connect() must dial a fresh one.
            connectionUsed = true
            messageContinuation.finish()
            logger.debug("Network transport disconnected")
        }

        /// Sends data through the network connection
        ///
        /// This sends a JSON-RPC message through the NWConnection, adding a newline
        /// delimiter to mark the end of the message.
        ///
        /// - Parameter message: The JSON-RPC message to send
        /// - Throws: MCPError for transport failures or connection issues
        public func send(_ message: Data) async throws {
            guard isConnected else {
                throw MCPError.internalError("Transport not connected")
            }

            // Add newline as delimiter
            var messageWithNewline = message
            messageWithNewline.append(UInt8(ascii: "\n"))

            // Use a main-isolated variable to track continuation state
            let sendContinuationResumed = MainFlag()

            try await withCheckedThrowingContinuation {
                [weak self] (continuation: CheckedContinuation<Void, Swift.Error>) in
                guard let self = self else {
                    continuation.resume(throwing: MCPError.internalError("Transport deallocated"))
                    return
                }

                connection.send(
                    content: messageWithNewline,
                    contentContext: .defaultMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] error in
                        Task { @MainActor [weak self] in
                            if !sendContinuationResumed.flag {
                                sendContinuationResumed.flag = true
                                if let error = error {
                                    await self?.handleSendFailure(error)
                                    continuation.resume(
                                        throwing: MCPError.internalError("Send error: \(error)"))
                                } else {
                                    continuation.resume()
                                }
                            }
                        }
                    })
            }
        }

        /// Logs a failed send, and schedules a reconnection when it shows the connection was lost
        private func handleSendFailure(_ error: NWError) {
            logger.error("Send error: \(error)")

            // Check if we should attempt to reconnect on send failure
            guard !isStopping && reconnectionConfig.enabled && isConnected && error.isConnectionLost
            else { return }

            logger.warning("Connection appears broken, will attempt to reconnect...")

            // Schedule connection restart
            Task { [weak self] in
                guard let self = self else { return }

                await self.setIsConnected(false)

                try? await Task.sleep(for: .milliseconds(500))

                let currentIsStopping = await self.isStopping
                if !currentIsStopping {
                    // connect() cancels the lost connection and dials a fresh one. Cancelling it
                    // here as well could cancel the one another loss's connect() just dialed.
                    try? await self.connect()
                }
            }
        }

        /// Receives data in an async sequence
        ///
        /// This returns an AsyncThrowingStream that emits Data objects representing
        /// each JSON-RPC message received from the network connection.
        ///
        /// - Returns: An AsyncThrowingStream of Data objects
        public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
            return messageStream
        }

        /// Continuous loop to receive and process incoming messages
        ///
        /// This method runs continuously while the connection is active,
        /// receiving data and yielding complete messages to the message stream.
        /// Messages are delimited by newline characters. A heartbeat from the peer is
        /// 12 bytes with no newline after it, and its timestamp can contain a newline
        /// byte, so it is consumed by length where a message would start. A message longer
        /// than `maxMessageLength`, or than a larger `maxReceiveBufferSize`, ends the stream;
        /// without a buffer size limit a message has no limit.
        private func receiveLoop() async {
            var buffer = Data()
            // The bytes at the start of `buffer` already searched for a newline, so each read
            // searches only the bytes it added.
            var searched = 0
            let maxLength =
                bufferConfig.maxReceiveBufferSize.map { max($0, Self.maxMessageLength) } ?? Int.max
            var consecutiveEmptyReads = 0
            let maxConsecutiveEmptyReads = 5

            while isConnected && !Task.isCancelled && !isStopping {
                do {
                    let newData = try await receiveData()

                    // Check for EOF or empty data
                    if newData.isEmpty {
                        consecutiveEmptyReads += 1

                        if consecutiveEmptyReads >= maxConsecutiveEmptyReads {
                            logger.warning(
                                "Multiple consecutive empty reads (\(consecutiveEmptyReads)), possible connection issue"
                            )

                            // Check connection state
                            if connection.state != .ready {
                                logger.warning("Connection no longer ready, exiting receive loop")
                                if !isStopping {
                                    // Release the underlying socket and finish the stream so
                                    // receive() callers don't hang.
                                    isConnected = false
                                    heartbeatTask?.cancel()
                                    heartbeatTask = nil
                                    connection.cancel()
                                    messageContinuation.finish(throwing: MCPError.connectionClosed)
                                }
                                break
                            }
                        }

                        // Brief pause before retry
                        try await Task.sleep(for: .milliseconds(100))
                        continue
                    }

                    // Reset counter on successful data read
                    consecutiveEmptyReads = 0
                    buffer.append(newData)

                    // Process complete messages and heartbeats. A read can start or end anywhere
                    // in the byte stream, so a heartbeat is recognized only where a message would
                    // start: at the start of the stream, after a message, or after a heartbeat.
                    // A message never starts with the magic bytes: JSON text starts with `{`, `[`
                    // or whitespace. A line that does is framed by its newline like a message,
                    // unless it passes for a heartbeat (see `Heartbeat.isAtStart(of:)`).
                    var tooLong = false
                    while !buffer.isEmpty {
                        if Heartbeat.mayStart(buffer) {
                            // Wait for the rest of the heartbeat.
                            guard buffer.count >= Heartbeat.encodedLength else { break }
                            if Heartbeat.isAtStart(of: buffer) {
                                let heartbeatData = Data(buffer.prefix(Heartbeat.encodedLength))
                                buffer = buffer.dropFirst(Heartbeat.encodedLength)
                                searched = 0

                                logger.trace("Received heartbeat from peer")
                                if let heartbeat = Heartbeat.from(data: heartbeatData) {
                                    logger.trace("Heartbeat timestamp: \(heartbeat.timestamp)")
                                }
                                continue
                            }
                        }

                        let unsearched = buffer[(buffer.startIndex + searched)...]
                        guard let newlineIndex = unsearched.firstIndex(of: UInt8(ascii: "\n")) else {
                            searchedByteCount &+= unsearched.count
                            searched = buffer.count
                            break
                        }
                        searchedByteCount &+= newlineIndex + 1 - unsearched.startIndex
                        let messageData = buffer[..<newlineIndex]
                        buffer = buffer[(newlineIndex + 1)...]
                        searched = 0

                        guard messageData.count <= maxLength else {
                            tooLong = true
                            break
                        }
                        if !messageData.isEmpty {
                            logger.debug(
                                "Message received", metadata: ["size": "\(messageData.count)"])
                            messageContinuation.yield(Data(messageData))
                        }
                    }
                    // A message over the limit, or the unterminated start of one, ends the stream
                    // and releases the connection instead of growing the buffer without bound or
                    // skipping to the next line.
                    if tooLong || buffer.count > maxLength {
                        if !isStopping {
                            logger.error(
                                "Received a message longer than the limit",
                                metadata: ["limit": "\(maxLength)"])
                            isConnected = false
                            heartbeatTask?.cancel()
                            heartbeatTask = nil
                            connection.cancel()
                            messageContinuation.finish(
                                throwing: MCPError.internalError(Self.messageTooLong(limit: maxLength)))
                        }
                        break
                    }
                    // Slicing only moves startIndex, and the next append grows the same
                    // storage, so drop the consumed prefix.
                    if buffer.startIndex != 0 {
                        buffer = buffer.isEmpty ? Data() : Data(buffer)
                    }
                    receiveBufferSpan = buffer.endIndex
                } catch let error as NWError {
                    if !Task.isCancelled && !isStopping {
                        logger.error("Network error occurred", metadata: ["error": "\(error)"])

                        // Check for specific connection-related errors
                        if error.isConnectionLost {
                            // If we should reconnect, don't finish the message stream yet
                            if reconnectionConfig.enabled
                                && reconnectAttempt < reconnectionConfig.maxAttempts
                            {
                                reconnectAttempt += 1
                                logger.warning(
                                    "Network connection lost, attempting reconnection (\(reconnectAttempt)/\(reconnectionConfig.maxAttempts))..."
                                )

                                // Mark as not connected while attempting reconnection
                                isConnected = false

                                // Schedule reconnection attempt
                                Task {
                                    let delay = reconnectionConfig.backoffDelay(
                                        for: reconnectAttempt)
                                    try? await Task.sleep(for: .seconds(delay))

                                    if !isStopping {
                                        // connect() cancels the lost connection and dials a fresh
                                        // one. Cancelling it here as well could cancel the one
                                        // another loss's connect() just dialed.
                                        try? await self.connect()

                                        // If connect succeeded, a new receive loop will be started
                                    }
                                }

                                // Exit this receive loop since we're starting a new one after reconnect
                                break
                            } else {
                                // We're not reconnecting, finish the message stream with error
                                // and release the underlying socket so it doesn't leak in CLOSE_WAIT.
                                connection.cancel()
                                messageContinuation.finish(
                                    throwing: MCPError.transportError(error))
                                break
                            }
                        } else {
                            // For other network errors, log but continue trying
                            do {
                                try await Task.sleep(for: .milliseconds(100))  // 100ms pause
                                continue
                            } catch {
                                logger.error("Failed to sleep after network error: \(error)")
                                break
                            }
                        }
                    }
                    break
                } catch {
                    if !Task.isCancelled && !isStopping {
                        logger.error("Receive error: \(error)")

                        if reconnectionConfig.enabled
                            && reconnectAttempt < reconnectionConfig.maxAttempts
                        {
                            // Similar reconnection logic for other errors
                            reconnectAttempt += 1
                            logger.warning(
                                "Error during receive, attempting reconnection (\(reconnectAttempt)/\(reconnectionConfig.maxAttempts))..."
                            )

                            isConnected = false

                            Task {
                                let delay = reconnectionConfig.backoffDelay(for: reconnectAttempt)
                                try? await Task.sleep(for: .seconds(delay))

                                if !isStopping {
                                    // connect() cancels the lost connection; see above.
                                    try? await connect()
                                }
                            }

                            break
                        } else {
                            // Not reconnecting: release the underlying socket so it doesn't
                            // leak in CLOSE_WAIT (e.g. when the peer closes gracefully).
                            connection.cancel()
                            messageContinuation.finish(throwing: error)
                        }
                    }
                    break
                }
            }

            // If stopping normally, finish the stream without error
            if isStopping {
                logger.debug("Receive loop stopping normally")
                messageContinuation.finish()
            }
        }

        /// Receives a chunk of data from the network connection
        ///
        /// - Returns: The received data chunk
        /// - Throws: Network errors or transport failures
        private func receiveData() async throws -> Data {
            // Use a main-isolated variable to track continuation state
            let receiveContinuationResumed = MainFlag()

            return try await withCheckedThrowingContinuation {
                [weak self] (continuation: CheckedContinuation<Data, Swift.Error>) in
                guard let self = self else {
                    continuation.resume(throwing: MCPError.internalError("Transport deallocated"))
                    return
                }

                let maxLength = bufferConfig.maxReceiveBufferSize ?? Int.max
                connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) {
                    content, _, isComplete, error in
                    Task { @MainActor in
                        if !receiveContinuationResumed.flag {
                            receiveContinuationResumed.flag = true
                            if let error = error {
                                continuation.resume(throwing: MCPError.transportError(error))
                            } else if let content = content {
                                continuation.resume(returning: content)
                            } else if isComplete {
                                self.logger.trace("Connection completed by peer")
                                continuation.resume(throwing: MCPError.connectionClosed)
                            } else {
                                // EOF: Resume with empty data instead of throwing an error
                                continuation.resume(returning: Data())
                            }
                        }
                    }
                }
            }
        }

        private func setLastHeartbeatTime(_ time: Date) {
            self.lastHeartbeatTime = time
        }

        private func setIsConnected(_ connected: Bool) {
            self.isConnected = connected
        }
    }
    @MainActor final class MainFlag { var flag = false }

    extension NWError {
        /// Whether this error indicates a connection has been lost or reset.
        fileprivate var isConnectionLost: Bool {
            let nsError = self as NSError
            return nsError.code == 57  // Socket is not connected (EHOSTUNREACH or ENOTCONN)
                || nsError.code == 54  // Connection reset by peer (ECONNRESET)
        }
    }
#endif
