import Foundation
import Logging

#if canImport(Network)
    import Network
    import Synchronization

    /// The parts of `NWConnection` that ``NetworkTransport`` uses, so tests can substitute a mock.
    protocol NetworkConnectionProtocol: AnyObject, Sendable {
        var state: NWConnection.State { get }
        var currentPath: NWPath? { get }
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

    extension NWConnection: NetworkConnectionProtocol {}

    /// A transport that carries newline-delimited JSON-RPC messages over an `NWConnection`.
    ///
    /// The transport sends each message as one line of JSON text ending in a newline, and sends
    /// nothing else. It has no keep-alive of its own, and a failed send doesn't end the
    /// connection: to check that the peer is still there, call ``Client/ping()`` periodically,
    /// which sends `server/discover` at 2026-07-28. To have the system detect a TCP connection
    /// whose peer went away without closing it, turn on TCP keepalive in the parameters of the
    /// connection you pass in (`NWProtocolTCP.Options` `enableKeepalive` and `keepaliveIdle`, as
    /// in the example below). Once keepalive gives up, the read in progress fails, which
    /// finishes the receive stream or, with reconnection on, reconnects.
    ///
    /// The transport frames messages by newlines, and reads a close by the peer from a completed
    /// final content context, the end of the stream on TCP. On a protocol whose messages each
    /// complete a context that isn't final, such as UDP or WebSocket, it keeps reading after
    /// each message. `NetworkTransport` sees only framed messages and never inspects HTTP headers:
    /// a WebSocket server on `NWListener` that browsers can reach must inspect the upgrade headers
    /// in `NWProtocolWebSocket.Options.setClientRequestHandler(_:handler:)` (returning a `.reject`
    /// response when `Origin` or `Host` is disallowed) or terminate WebSocket in an HTTP server
    /// that enforces `Origin` and `Host`; a raw TCP listener has no HTTP headers to validate and
    /// can be reached by cross-protocol browser requests on loopback, so authenticate peers at the
    /// transport layer (for example TLS with client certificates) rather than exposing it
    /// unauthenticated where a browser can reach it.
    ///
    /// A received message longer than `maximumMessageLength` (16 MiB by default) ends the receive
    /// stream with `internalError` and cancels the connection. The 12-byte heartbeat frames that a
    /// 0.12 `NetworkTransport` sends are skipped where a message would start, so a 0.12 peer
    /// keeps working.
    ///
    /// ## Connecting
    ///
    /// ``connect()`` returns once the connection is ready. While the connection waits for a usable
    /// network path (`.waiting`), `connect()` keeps waiting: `NWConnection` tries again by itself
    /// when the path changes, and when the user grants Local Network access. A connection that
    /// fails (`.failed`, for example refused or reset) ends `connect()` with
    /// `MCPError.transportError` wrapping its `NWError`, unless reconnection is on.
    /// `connectTimeout`, 30 seconds by default, bounds the whole call: once it passes,
    /// `connect()` cancels the connection, logs the path's `unsatisfiedReason`, and throws
    /// `MCPError.transportError` wrapping the last `NWError` it saw, or `ETIMEDOUT`.
    ///
    /// Reconnection is off by default; see ``ReconnectionConfiguration`` for when to turn it on.
    /// A graceful close by the peer finishes the receive stream with ``MCPError/connectionClosed``
    /// and never reconnects.
    ///
    /// ## Local network and watchOS
    ///
    /// - A peer on the local network needs Local Network access on iOS, iPadOS, visionOS and
    ///   macOS. Add `NSLocalNetworkUsageDescription` to the app's `Info.plist`. The first
    ///   connection waits while the system shows the Local Network prompt; if the user denies
    ///   access, `connect()` throws once `connectTimeout` passes and logs `localNetworkDenied`.
    ///   See [TN3179: Understanding local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).
    /// - On watchOS, an app may use `NWConnection` only while it streams audio, during a CallKit
    ///   call, or for a DeviceDiscoveryUI listener. Otherwise the connection stays waiting with
    ///   `ENETDOWN`, and `connect()` throws once `connectTimeout` passes. Use
    ///   ``HTTPClientTransport`` there: watchOS allows `URLSession`.
    ///   See [TN3135: Low-level networking on watchOS](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos).
    ///
    /// - Important: This transport is available on Apple platforms only, as it depends on the
    ///   Network framework.
    ///
    /// ## Example Usage
    ///
    /// ```swift
    /// import MCP
    /// import Network
    ///
    /// // TCP keepalive detects a peer that went away without closing the connection.
    /// let tcp = NWProtocolTCP.Options()
    /// tcp.enableKeepalive = true
    /// tcp.keepaliveIdle = 30
    ///
    /// let connection = NWConnection(
    ///     host: NWEndpoint.Host("localhost"),
    ///     port: NWEndpoint.Port(8080)!,
    ///     using: NWParameters(tls: nil, tcp: tcp)
    /// )
    /// let transport = NetworkTransport(connection: connection)
    ///
    /// let client = Client(name: "MyApp", version: "1.0.0")
    /// try await client.connect(transport: transport)
    /// ```
    public actor NetworkTransport: Transport {
        /// The frame a 0.12 `NetworkTransport` sent every 15 seconds by default: the bytes of
        /// U+1F493 and a little-endian `UInt64` of milliseconds since 2001, with no newline.
        ///
        /// The transport no longer sends it, and skips it on receive so a 0.12 peer keeps
        /// working with a 1.x one. Remove the skip in 2.0.
        struct Heartbeat: Hashable, Sendable {
            /// The bytes a heartbeat starts with: U+1F493 in UTF-8.
            private static let magicBytes: [UInt8] = [0xF0, 0x9F, 0x92, 0x93]

            /// When the heartbeat was created.
            let timestamp: Date

            /// Creates a heartbeat with `timestamp`.
            init(timestamp: Date = Date()) {
                self.timestamp = timestamp
            }

            /// The heartbeat as a 0.12 peer sends it.
            var data: Data {
                var result = Data(Self.magicBytes)
                let milliseconds = UInt64(timestamp.timeIntervalSinceReferenceDate * 1000)
                withUnsafeBytes(of: milliseconds.littleEndian) { result.append(contentsOf: $0) }
                return result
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
                    .withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                return milliseconds >> 48 == 0
            }
        }

        /// Whether and how a ``NetworkTransport`` dials a new connection after a failure.
        ///
        /// Reconnection is off by default (``disabled``). Turn it on for an outbound connection
        /// to a peer that keeps no session per connection, for example a server at 2026-07-28.
        /// At the handshake revisions (2025-11-25 and earlier), the server's session doesn't
        /// survive a reconnect, so the client's later requests fail; create a new transport and
        /// client instead.
        ///
        /// With reconnection on:
        ///
        /// - ``NetworkTransport/connect()`` retries a connection that fails (`.failed`) on a new
        ///   connection after a backoff, within ``maximumAttempts`` total dial attempts. A connection that waits for
        ///   a network path (`.waiting`) uses no attempt.
        /// - When the connection is lost after it was ready, the transport dials again under the
        ///   same rules. If that fails, the receive stream finishes with the error.
        /// - The transport's `connectTimeout` bounds each dial: every attempt, wait and
        ///   backoff.
        ///
        /// A graceful close by the peer never reconnects, and neither does a failed send: the
        /// receive loop sees the same loss and owns the reconnection.
        ///
        /// Each new connection goes to the first connection's endpoint, with its parameters, so
        /// reconnection is for outbound connections only. A connection accepted from an
        /// `NWListener` would dial the remote client's ephemeral port.
        public struct ReconnectionConfiguration: Hashable, Sendable {
            /// Whether the transport dials a new connection after a failure.
            public var isEnabled: Bool
            /// Total dial attempts, including the first. Clamped to at least one.
            public var maximumAttempts: Int {
                didSet { maximumAttempts = max(1, maximumAttempts) }
            }
            /// Delay before the first retry. Negative values clamp to zero.
            /// ``backoffDelay(forAttempt:)`` never waits longer than ``maximumDelay``.
            public var initialDelay: Duration {
                didSet { initialDelay = max(.zero, initialDelay) }
            }
            /// Upper bound of every backoff delay, the first included. Negative values
            /// clamp to zero. Clamped on its own, like ``RetryPolicy/maximumDelay``, so the
            /// order in which the two delays are set does not matter.
            public var maximumDelay: Duration {
                didSet { maximumDelay = max(.zero, maximumDelay) }
            }
            /// Exponential multiplier, clamped to one if non-finite or below one.
            public var multiplier: Double {
                didSet { if !multiplier.isFinite || multiplier < 1 { multiplier = 1 } }
            }

            /// Creates a reconnection configuration with clamped values.
            ///
            /// - Parameters:
            ///   - isEnabled: Whether to retry failed connections. Defaults to true.
            ///   - maximumAttempts: Total dial attempts including the first. Defaults to five.
            ///   - initialDelay: First retry delay. Defaults to 500 milliseconds.
            ///   - maximumDelay: Upper bound of every delay. Defaults to 30 seconds.
            ///   - multiplier: Finite exponential multiplier, at least one. Defaults to 1.5.
            public init(
                isEnabled: Bool = true,
                maximumAttempts: Int = 5,
                initialDelay: Duration = .milliseconds(500),
                maximumDelay: Duration = .seconds(30),
                multiplier: Double = 1.5
            ) {
                self.isEnabled = isEnabled
                self.maximumAttempts = max(1, maximumAttempts)
                self.initialDelay = max(.zero, initialDelay)
                self.maximumDelay = max(.zero, maximumDelay)
                self.multiplier = multiplier.isFinite && multiplier >= 1 ? multiplier : 1
            }

            /// Reconnection enabled with five total attempts and exponential backoff.
            public static let enabled = ReconnectionConfiguration()

            /// Reconnection disabled, the transport's default.
            public static let disabled = ReconnectionConfiguration(isEnabled: false)

            /// Returns `initialDelay * multiplier^(attempt - 1)`, capped at ``maximumDelay``.
            ///
            /// The result is deterministic. The transport's reconnect sleeps apply equal jitter to
            /// it, so they last between half this delay and all of it.
            ///
            /// - Parameter attempt: The retry's one-based index; lower values use the first delay.
            /// - Returns: The bounded delay before the next dial attempt.
            public func backoffDelay(forAttempt attempt: Int) -> Duration {
                guard attempt > 1, initialDelay > .zero else { return min(initialDelay, maximumDelay) }
                let initial = initialDelay.components
                let maximum = maximumDelay.components
                let base = Double(initial.seconds) + Double(initial.attoseconds) / 1e18
                let cap = Double(maximum.seconds) + Double(maximum.attoseconds) / 1e18
                let seconds = base * pow(multiplier, Double(attempt - 1))
                guard seconds.isFinite, seconds < cap else { return maximumDelay }
                return min(.seconds(seconds), maximumDelay)
            }

            /// ``backoffDelay(forAttempt:)`` with equal jitter: from half the
            /// delay up to all of it, so clients reconnecting after a server
            /// outage do not retry in lockstep.
            ///
            /// - Parameter randomUnit: A value in `0...1`; injected by tests.
            func jitteredBackoffDelay(
                forAttempt attempt: Int,
                randomUnit: () -> Double = { Double.random(in: 0.0...1.0) }
            ) -> Duration {
                let base = backoffDelay(forAttempt: attempt)
                guard base > .zero else { return .zero }
                let rawUnit = randomUnit()
                let unit = rawUnit.isFinite ? min(max(rawUnit, 0.0), 1.0) : 1.0
                let scale = 0.5 + 0.5 * unit
                let (seconds, attoseconds) = base.components
                let totalSeconds = Double(seconds) + Double(attoseconds) * 1e-18
                let jittered = totalSeconds * scale
                guard jittered.isFinite, jittered > 0 else { return .zero }
                let maxTimeoutSeconds = Double(NetworkTransport.maxTimeoutDuration.components.seconds)
                guard jittered < maxTimeoutSeconds else {
                    return min(base, NetworkTransport.maxTimeoutDuration)
                }
                return min(.seconds(jittered), base)
            }

            /// Renamed to ``multiplier``.
            @available(*, unavailable, renamed: "multiplier")
            public var backoffMultiplier: Double { fatalError() }

            /// Renamed to ``enabled``.
            @available(
                *, unavailable, renamed: "enabled",
                message: "Reconnection is off by default (.disabled); .enabled is the old .default"
            )
            public static var `default`: ReconnectionConfiguration { fatalError() }

            /// The attempt count now includes the first dial.
            @available(*, unavailable, message: "maximumAttempts counts total attempts including the first; pass maxAttempts + 1 and use multiplier")
            public init(enabled: Bool = true, maxAttempts: Int = 5, backoffMultiplier: Double = 1.5) {
                fatalError()
            }

            /// The attempt count now includes the first dial.
            @available(*, unavailable, message: "maximumAttempts counts total attempts including the first; pass maxAttempts + 1")
            public var maxAttempts: Int { fatalError() }

            /// Replaced by ``backoffDelay(forAttempt:)``.
            @available(*, unavailable, message: "Use backoffDelay(forAttempt:), which returns a Duration")
            public func backoffDelay(for attempt: Int) -> TimeInterval { fatalError() }
        }

        /// Holds a weak reference to a ``NetworkTransport`` so the detached receive loop task
        /// does not retain the transport when dropped without calling ``disconnect()``.
        private struct WeakTransport: Sendable {
            private(set) weak var value: NetworkTransport?

            init(_ transport: NetworkTransport) {
                self.value = transport
            }
        }

        /// What one read from the connection brought.
        private enum Read: Sendable {
            /// Bytes from the peer; `peerClosed` when they are the last it sends.
            case data(Data, peerClosed: Bool)
            /// The peer closed the connection gracefully, with no more bytes.
            case closedByPeer
        }

        /// Framing state for the receive loop on the current connection.
        private struct ReadState {
            var buffer = Data()
            /// The bytes at the start of `buffer` already searched for a newline, so each read
            /// searches only the bytes it added.
            var searched = 0
            var consecutiveEmptyReads = 0
        }

        /// Parameters for driving a reconnection loop without holding a strong reference to `self`.
        private struct ReconnectPlan: Sendable {
            let deadline: ContinuousClock.Instant
            let initialError: NWError?
            let reconnection: ReconnectionConfiguration
            let logger: Logger
        }

        /// Next step returned to the static receive loop after processing one read outcome.
        private enum ReadAction: Sendable {
            case continueReading(any NetworkConnectionProtocol)
            case sleepThenContinue
            case reconnect(ReconnectPlan)
            case stop
        }

        /// Result of synchronously installing `stateUpdateHandler` and starting a connection on the actor.
        private enum StartedAttempt: Sendable {
            case immediate(AttemptOutcome, connection: any NetworkConnectionProtocol)
            case alreadyCancelled
            case pending(
                connection: any NetworkConnectionProtocol,
                events: AsyncStream<ConnectEvent>,
                continuation: AsyncStream<ConnectEvent>.Continuation,
                lastError: NWError?
            )
        }

        /// What a wait for a connection, or a backoff, can wake up for.
        enum ConnectEvent: Sendable {
            case state(NWConnection.State)
            case deadline
            case stopped
        }

        /// How one connection attempt ended, when it didn't throw.
        private enum AttemptOutcome {
            case ready
            case failed(NWError)
            /// The deadline passed; `lastError` is the last error the connection waited with.
            case timedOut(lastError: NWError?)
        }

        // State tracking
        private var isConnected = false
        /// Whether ``disconnect()`` ran.
        private var isStopping = false
        /// Whether the connection ended for good: ``disconnect()`` ran, or the receive stream
        /// finished without a reconnection. Sends then throw `connectionClosed`.
        private var isClosed = false
        /// Whether the receive loop is dialing a new connection after a lost one.
        private var isReconnecting = false
        /// Wakes the wait for a connection, or the backoff, in progress, for ``disconnect()``.
        private(set) var wakeOnStop: AsyncStream<ConnectEvent>.Continuation?
        /// The task that reads messages, and reconnects, from ``connect()`` on. ``disconnect()``
        /// cancels it; tests wait for it to end.
        private(set) var receiveLoopTask: Task<Void, Never>?
        private var readState = ReadState()
        private let messageStream: AsyncThrowingStream<Data, Swift.Error>
        private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
        /// The bytes the receive buffer's storage spans after the last read was parsed: the
        /// unparsed remainder, plus any consumed prefix still held. Tests check it stays bounded.
        private(set) var receiveBufferSpan = 0
        /// The bytes the receive loop has searched for a newline. Tests check that a message
        /// received in many pieces is searched once, not again with each read.
        private(set) var searchedByteCount = 0
        /// The number of reconnect backoff sleeps entered by the receive loop. Tests synchronize
        /// on this to drop or disconnect deterministically during backoff.
        private(set) var reconnectBackoffCount = 0

        /// The default limit of a received message: the limit of one SSE line in
        /// `HTTPClientTransport`.
        static let maxMessageLength = ServerSentEventParser.maxLineLength

        /// The most bytes one read asks for. It bounds one chunk, not a message.
        static let readLength = 1 << 20

        private static let maxConsecutiveEmptyReads = 5

        /// The error of a received message longer than `limit` bytes.
        static func messageTooLong(limit: Int) -> String {
            limit == maxMessageLength
                ? "Message longer than 16 MiB" : "Message longer than \(limit) bytes"
        }

        /// The connection in use. Each attempt after the first replaces it.
        private var connection: any NetworkConnectionProtocol
        // Whether `connection` has been started or cancelled. Such a connection is never reused,
        // because a cancelled NWConnection cannot be restarted. Tracked here because
        // `connection.state` reports `.cancelled` only once the platform delivers it on the
        // connection's queue, not when `cancel()` returns.
        private var connectionUsed = false
        // Whether a connect() is running, so a second one cannot replace its connection.
        private var isConnecting = false

        // Builds a fresh connection for each connection attempt after the first. A cancelled
        // NWConnection cannot be restarted, so a retry uses a new connection to the same endpoint.
        private let makeConnection: () -> any NetworkConnectionProtocol

        /// The queue every connection delivers its events on.
        private let queue = DispatchQueue(label: "mcp.transport.network")

        /// Logger instance for transport-related events
        public nonisolated let logger: Logger

        // Configuration, internal so tests can check the initializer's defaults
        let maximumMessageLength: Int
        let connectTimeout: Duration
        let reconnection: ReconnectionConfiguration

        /// Creates a transport over `connection`.
        ///
        /// - Parameters:
        ///   - connection: The connection to use. With reconnection on, each later attempt dials
        ///     a new connection to `connection.endpoint` with the same parameters, so
        ///     reconnection is for outbound connections only.
        ///   - maximumMessageLength: The most bytes a received message may hold; a longer one
        ///     ends the receive stream with `internalError` and cancels the connection. Defaults
        ///     to 16 MiB, also the default SSE line limit in ``HTTPClientTransport``. Pass `Int.max` for
        ///     no limit. Must be positive.
        ///   - connectTimeout: How long ``connect()`` may take in all, across every attempt,
        ///     wait and backoff; a reconnect after a lost connection gets the same limit.
        ///     Defaults to 30 seconds. Must be positive.
        ///   - reconnection: Whether and how to reconnect. Defaults to
        ///     ``ReconnectionConfiguration/disabled``.
        ///   - logger: The logger; a no-op logger when `nil`.
        public init(
            connection: NWConnection,
            maximumMessageLength: Int = 16 << 20,
            connectTimeout: Duration = .seconds(30),
            reconnection: ReconnectionConfiguration = .disabled,
            logger: Logger? = nil
        ) {
            // Capture the endpoint and parameters so a retry can build a fresh connection rather
            // than restart the cancelled one, which the platform does not allow.
            let endpoint = connection.endpoint
            let parameters = connection.parameters
            self.init(
                first: connection,
                makeConnection: { NWConnection(to: endpoint, using: parameters) },
                maximumMessageLength: maximumMessageLength,
                connectTimeout: connectTimeout,
                reconnection: reconnection,
                logger: logger
            )
        }

        /// Removed in 1.0: ``NetworkTransport`` no longer sends heartbeats.
        @available(*, unavailable, message: "NetworkTransport no longer sends heartbeats")
        public struct HeartbeatConfiguration: Hashable, Sendable {
            /// Removed in 1.0.
            public static var `default`: Self { fatalError() }
            /// Removed in 1.0.
            public static var disabled: Self { fatalError() }
            /// Removed in 1.0.
            public init(enabled: Bool = true, interval: TimeInterval = 15.0) { fatalError() }
        }

        /// Replaced by the `maximumMessageLength` parameter of
        /// ``init(connection:maximumMessageLength:connectTimeout:reconnection:logger:)``.
        @available(
            *, unavailable,
            message: "Pass maximumMessageLength to NetworkTransport.init(connection:maximumMessageLength:connectTimeout:reconnection:logger:) instead"
        )
        public struct BufferConfiguration: Hashable, Sendable {
            /// Replaced by the default `maximumMessageLength` (16 MiB).
            public static var `default`: Self { fatalError() }
            /// Replaced by `maximumMessageLength: .max`.
            public static var unlimited: Self { fatalError() }
            /// Replaced by the `maximumMessageLength` parameter.
            public init(maxReceiveBufferSize: Int? = 10 * 1024 * 1024) { fatalError() }
        }

        /// Replaced by ``init(connection:maximumMessageLength:connectTimeout:reconnection:logger:)``.
        @available(
            *, unavailable,
            message: "Use init(connection:maximumMessageLength:connectTimeout:reconnection:logger:) instead"
        )
        public init(
            connection: NWConnection,
            logger: Logger? = nil,
            heartbeatConfig: HeartbeatConfiguration = .default,
            reconnectionConfig: ReconnectionConfiguration = .enabled,
            bufferConfig: BufferConfiguration = .default
        ) {
            fatalError()
        }

        /// Creates a transport whose every attempt uses `connection`.
        init(
            _ connection: any NetworkConnectionProtocol,
            maximumMessageLength: Int = 16 << 20,
            connectTimeout: Duration = .seconds(30),
            reconnection: ReconnectionConfiguration = .disabled,
            logger: Logger? = nil
        ) {
            self.init(
                first: connection,
                makeConnection: { connection },
                maximumMessageLength: maximumMessageLength,
                connectTimeout: connectTimeout,
                reconnection: reconnection,
                logger: logger
            )
        }

        /// Designated initializer. `makeConnection` builds a fresh connection for each
        /// connection attempt after the first.
        init(
            first connection: any NetworkConnectionProtocol,
            makeConnection: @escaping () -> any NetworkConnectionProtocol,
            maximumMessageLength: Int = 16 << 20,
            connectTimeout: Duration = .seconds(30),
            reconnection: ReconnectionConfiguration = .disabled,
            logger: Logger? = nil
        ) {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            precondition(connectTimeout > .zero, "connectTimeout must be positive")
            self.connection = connection
            self.makeConnection = makeConnection
            self.logger =
                logger
                ?? Logger(
                    label: "mcp.transport.network",
                    factory: { _ in SwiftLogNoOpLogHandler() }
                )
            self.maximumMessageLength = maximumMessageLength
            self.connectTimeout = connectTimeout
            self.reconnection = reconnection

            (messageStream, messageContinuation) = AsyncThrowingStream.makeStream()
        }

        deinit {
            if connectionUsed {
                connection.cancel()
            }
            receiveLoopTask?.cancel()
            messageContinuation.finish()
        }

        // MARK: - Connecting

        /// Opens the connection and starts reading messages from it.
        ///
        /// Returns once the connection is ready. A connection that waits for a network path
        /// keeps waiting; one that fails is retried only with reconnection on. The whole call
        /// takes at most `connectTimeout`.
        ///
        /// - Throws: ``MCPError/transportError(_:)`` wrapping the connection's `NWError`
        ///   when no attempt remains, or the last error (`ETIMEDOUT` when none was seen)
        ///   once `connectTimeout` passes;
        ///   ``MCPError/connectionClosed`` when ``disconnect()`` runs meanwhile, after
        ///   ``disconnect()``, or once the connection ended; `CancellationError` when the task is
        ///   cancelled; or ``MCPError/alreadyConnected`` when the transport is already connected
        ///   (also while it reconnects after a lost connection) or another `connect()` is still
        ///   in progress.
        public func connect() async throws {
            guard !isConnected, !isReconnecting else {
                throw MCPError.alreadyConnected
            }
            guard !isClosed else {
                throw MCPError.connectionClosed
            }
            // A second connect() while one is dialing would cancel and replace the connection the
            // first is waiting on, and the two would go on cancelling each other's attempts.
            guard !isConnecting else {
                throw MCPError.alreadyConnected
            }
            isConnecting = true
            defer { isConnecting = false }

            do {
                try await dial(until: Self.deadline(after: connectTimeout))
            } catch {
                if error is CancellationError || error is MCPError { throw error }
                throw MCPError.transportError(error)
            }
            isConnected = true
            readState = ReadState()
            logger.debug("Network transport connected")
            receiveLoopTask = Self.makeReceiveLoopTask(WeakTransport(self))
        }

        /// Dials until the connection is ready.
        ///
        /// A `.failed` connection uses an attempt and, with reconnection on, is retried on a new
        /// connection after a backoff; `.waiting` uses none. At `deadline` it cancels the
        /// connection, logs the path's `unsatisfiedReason` and throws the last `NWError` seen,
        /// or `ETIMEDOUT` when there was none.
        private func dial(until deadline: ContinuousClock.Instant) async throws {
            try await Self.runDialLoop(
                until: deadline,
                reconnection: reconnection,
                logger: logger,
                attemptOnce: {
                    // disconnect() may have run during the backoff; do not dial after it, or the
                    // fresh connection would outlive the disconnect with nothing able to release it.
                    guard !isStopping else { throw MCPError.connectionClosed }
                    // A connection that was started or cancelled cannot be started again, so dial a
                    // fresh one. cancel() repeats harmlessly if it already ran.
                    if connectionUsed {
                        connection.cancel()
                        replaceConnection()
                    }
                    let outcome = try await attempt(until: deadline)
                    if case .failed = outcome {
                        // Release the failed connection, so it does not keep dialing during the
                        // backoff, and a cancelled backoff cannot leak it.
                        connection.cancel()
                    }
                    return outcome
                },
                sleepBackoff: { delay, deadline in
                    try await backOff(delay, until: deadline)
                },
                giveUp: { lastError in
                    throw giveUp(lastError: lastError)
                }
            )
        }

        /// Shared retry/backoff/deadline loop used by both initial ``dial(until:)`` (inheriting
        /// actor isolation) and background ``runReconnect(_:on:)`` (running nonisolated with
        /// `isolation: nil` so `self` is never retained across backoff sleeps or dial waits).
        private static func runDialLoop(
            until deadline: ContinuousClock.Instant,
            reconnection: ReconnectionConfiguration,
            logger: Logger,
            isolation: isolated (any Actor)? = #isolation,
            attemptOnce: () async throws -> AttemptOutcome,
            sleepBackoff: (Duration, ContinuousClock.Instant) async throws -> Void,
            giveUp: (NWError?) async throws -> Never
        ) async throws {
            var failedAttempts = 0
            var lastError: NWError?
            while true {
                switch try await attemptOnce() {
                case .ready:
                    return

                case .timedOut(let waitingError):
                    try await giveUp(waitingError ?? lastError)

                case .failed(let error):
                    lastError = error
                    failedAttempts += 1
                    guard reconnection.isEnabled, failedAttempts < reconnection.maximumAttempts else {
                        throw error
                    }
                    logger.debug(
                        "Connection failed; retrying on a new connection",
                        metadata: [
                            "error": "\(LogRedaction.error(error))",
                            "attempt": "\(failedAttempts)/\(reconnection.maximumAttempts)",
                        ])
                    try await sleepBackoff(
                        reconnection.jitteredBackoffDelay(forAttempt: failedAttempts),
                        deadline
                    )
                    guard ContinuousClock.now < deadline else {
                        try await giveUp(lastError)
                    }
                }
            }
        }

        /// Replaces `connection` with a fresh one that has not been started.
        private func replaceConnection() {
            connection = makeConnection()
            connectionUsed = false
        }

        /// Starts `connection` and waits until it is ready, fails, or `deadline` passes.
        ///
        /// - Throws: ``MCPError/connectionClosed`` when ``disconnect()`` runs or the connection
        ///   is cancelled; `CancellationError` when the task is cancelled.
        private func attempt(until deadline: ContinuousClock.Instant) async throws -> AttemptOutcome {
            let connection = self.connection
            // Pre-check `.setup` before starting so a pre-stopped or pre-cancelled task leaves
            // `connectionUsed == false` and never calls `start(queue:)`.
            if case .setup = connection.state {
                guard !isStopping else { throw MCPError.connectionClosed }
                guard !Task.isCancelled else { throw CancellationError() }
            }
            connectionUsed = true
            guard !isStopping else {
                connection.cancel()
                throw MCPError.connectionClosed
            }

            switch Self.startConnectionAttempt(connection: connection, queue: queue, logger: logger) {
            case .immediate(let outcome, _):
                guard !Task.isCancelled else {
                    connection.cancel()
                    throw CancellationError()
                }
                return outcome

            case .alreadyCancelled:
                throw MCPError.connectionClosed

            case .pending(let connection, let events, let continuation, let lastError):
                wakeOnStop = continuation
                // Runs on the actor's executor, whether the attempt returns or throws.
                defer {
                    wakeOnStop = nil
                    continuation.finish()
                }
                do {
                    let outcome = try await Self.awaitConnectionEvents(
                        connection: connection,
                        deadline: deadline,
                        logger: logger,
                        initialLastError: lastError,
                        events: events,
                        continuation: continuation,
                        stoppedError: MCPError.connectionClosed
                    )
                    // A disconnect() can run while a terminal event is already buffered in the stream;
                    // do not mark the transport connected or report an NWError/timeout after stop.
                    guard !isStopping else {
                        connection.cancel()
                        throw MCPError.connectionClosed
                    }
                    return outcome
                } catch is CancellationError where isStopping {
                    connection.cancel()
                    throw MCPError.connectionClosed
                }
            }
        }

        /// Synchronously installs `stateUpdateHandler`, inspects the current `connection.state`,
        /// and calls `start(queue:)` if `.setup`. Always called on the `NetworkTransport` actor
        /// so `start(queue:)` never races with `disconnect()`, `deinit`, or cancellation handlers.
        private static func startConnectionAttempt(
            connection: any NetworkConnectionProtocol,
            queue: DispatchQueue,
            logger: Logger
        ) -> StartedAttempt {
            let (events, continuation) = AsyncStream<ConnectEvent>.makeStream()
            connection.stateUpdateHandler = { state in continuation.yield(.state(state)) }

            // Inspect the connection's current state after installing `stateUpdateHandler`
            // so no concurrent transition is missed: an already-`.cancelled`, `.failed`,
            // or `.ready` `NWConnection` does not re-fire `stateUpdateHandler` on `start()`.
            // An already-`.preparing` or `.waiting` connection was already started, so wait
            // on its state updates without calling `start(queue:)` a second time.
            switch connection.state {
            case .ready:
                connection.stateUpdateHandler = nil
                continuation.finish()
                return .immediate(.ready, connection: connection)

            case .failed(let error):
                connection.stateUpdateHandler = nil
                continuation.finish()
                logger.debug("Connection already failed", metadata: ["error": "\(LogRedaction.error(error))"])
                return .immediate(.failed(error), connection: connection)

            case .cancelled:
                connection.stateUpdateHandler = nil
                continuation.finish()
                logger.debug("Connection already cancelled")
                return .alreadyCancelled

            case .waiting(let error):
                return .pending(
                    connection: connection,
                    events: events,
                    continuation: continuation,
                    lastError: error
                )

            case .preparing:
                return .pending(
                    connection: connection,
                    events: events,
                    continuation: continuation,
                    lastError: nil
                )

            case .setup:
                connection.start(queue: queue)
                return .pending(
                    connection: connection,
                    events: events,
                    continuation: continuation,
                    lastError: nil
                )

            @unknown default:
                connection.start(queue: queue)
                return .pending(
                    connection: connection,
                    events: events,
                    continuation: continuation,
                    lastError: nil
                )
            }
        }

        /// Awaits state transitions on an already-started connection until `.ready`, `.failed`,
        /// `deadline`, or cancellation. Inherits caller isolation so `attempt(until:)` stays on
        /// the actor while `awaitReconnectAttempt` passes `isolation: nil` to avoid retaining `self`.
        private static func awaitConnectionEvents(
            connection: any NetworkConnectionProtocol,
            deadline: ContinuousClock.Instant,
            logger: Logger,
            initialLastError: NWError?,
            events: AsyncStream<ConnectEvent>,
            continuation: AsyncStream<ConnectEvent>.Continuation,
            stoppedError: any Swift.Error,
            isolation: isolated (any Actor)? = #isolation
        ) async throws -> AttemptOutcome {
            let timer = Self.signal(.deadline, to: continuation, at: deadline)
            defer {
                timer.cancel()
                connection.stateUpdateHandler = nil
                continuation.finish()
            }

            var lastError = initialLastError
            for await event in events {
                switch event {
                case .state(let state):
                    switch state {
                    case .ready:
                        guard !Task.isCancelled else {
                            connection.cancel()
                            throw CancellationError()
                        }
                        return .ready

                    case .waiting(let error):
                        // NWConnection tries again by itself when the path changes, and when the
                        // user grants Local Network access (TN3179), so keep waiting.
                        lastError = error
                        logger.debug(
                            "Connection waiting for a usable path",
                            metadata: [
                                "error": "\(LogRedaction.error(error))",
                                "unsatisfiedReason": "\(Self.unsatisfiedReason(of: connection))",
                            ])

                    case .failed(let error):
                        guard !Task.isCancelled else {
                            connection.cancel()
                            throw CancellationError()
                        }
                        logger.debug("Connection failed", metadata: ["error": "\(LogRedaction.error(error))"])
                        return .failed(error)

                    case .cancelled:
                        logger.debug("Connection cancelled")
                        throw MCPError.connectionClosed

                    case .preparing:
                        logger.debug("Connection preparing...")

                    case .setup:
                        logger.debug("Connection setup...")

                    @unknown default:
                        logger.warning("Unknown connection state")
                    }

                case .deadline:
                    guard !Task.isCancelled else {
                        connection.cancel()
                        throw CancellationError()
                    }
                    return .timedOut(lastError: lastError)

                case .stopped:
                    connection.cancel()
                    throw stoppedError
                }
            }

            // The stream ended without a terminal event, which happens only when the task is
            // cancelled while awaiting. Release the connection and throw rather than returning a
            // false success with isConnected == false and no receive loop.
            connection.cancel()
            throw CancellationError()
        }

        /// Waits `delay`, or until `deadline` if that comes first.
        ///
        /// - Throws: ``MCPError/connectionClosed`` when ``disconnect()`` runs; `CancellationError`
        ///   when the task is cancelled.
        func backOff(_ delay: Duration, until deadline: ContinuousClock.Instant) async throws {
            guard !isStopping else { throw MCPError.connectionClosed }
            let (events, continuation) = AsyncStream<ConnectEvent>.makeStream()
            let timer = Self.signal(.deadline, to: continuation, at: min(Self.deadline(after: delay), deadline))
            wakeOnStop = continuation
            defer {
                timer.cancel()
                wakeOnStop = nil
                continuation.finish()
            }

            for await event in events {
                switch event {
                case .deadline:
                    guard !isStopping else { throw MCPError.connectionClosed }
                    guard !Task.isCancelled else { throw CancellationError() }
                    return
                case .stopped: throw MCPError.connectionClosed
                case .state: continue
                }
            }
            throw CancellationError()
        }

        /// Cancels the connection once a dial runs out of time, logs why, and returns the error
        /// to throw: `lastError`, or `ETIMEDOUT` when there was none.
        private func giveUp(lastError: NWError?) -> NWError {
            let reason = Self.unsatisfiedReason(of: connection)
            connection.cancel()
            let error = lastError ?? NWError.posix(.ETIMEDOUT)
            logger.warning(
                "Connection not ready within the timeout",
                metadata: [
                    "timeout": "\(connectTimeout)",
                    "error": "\(LogRedaction.error(error))",
                    "unsatisfiedReason": "\(reason)",
                ])
            return error
        }

        /// The reason the connection's path is unsatisfied, such as `localNetworkDenied`, or
        /// `none` when it has no path.
        private static func unsatisfiedReason(of connection: any NetworkConnectionProtocol) -> String {
            connection.currentPath.map { "\($0.unsatisfiedReason)" } ?? "none"
        }

        /// Caps timeouts before adding them to `ContinuousClock.now` so values such
        /// as `.seconds(Int64.max)` cannot overflow `Instant` or `Task.sleep(until:)`.
        private static let maxTimeoutDuration: Duration = .seconds(Int64(100) * 365 * 24 * 60 * 60)

        private static func deadline(after duration: Duration) -> ContinuousClock.Instant {
            .now + min(duration, maxTimeoutDuration)
        }

        /// Yields `event` to `continuation` at `instant`, unless the returned task is cancelled
        /// first.
        private static func signal(
            _ event: ConnectEvent,
            to continuation: AsyncStream<ConnectEvent>.Continuation,
            at instant: ContinuousClock.Instant
        ) -> Task<Void, Never> {
            Task {
                do {
                    try await Task.sleep(until: instant, clock: .continuous)
                } catch {
                    return
                }
                continuation.yield(event)
            }
        }

        /// Closes the connection and finishes the stream that ``receive()`` returns.
        ///
        /// This also stops a ``connect()`` or a reconnection in progress, and releases the
        /// socket. Calling it again, or before ``connect()``, leaves the transport closed.
        public func disconnect() async {
            // Guard on isStopping, not isConnected, so a disconnect while connect() is still
            // dialing (when isConnected is false) stops it and releases the socket.
            guard !isStopping else { return }

            isStopping = true
            isClosed = true
            isConnected = false
            isReconnecting = false
            // NWConnection reports .cancelled later, on its queue, or not at all if it was never
            // started, so wake a dial or backoff in progress directly.
            wakeOnStop?.yield(.stopped)

            connection.cancel()
            // The connection may never have been started, but once cancelled it cannot be.
            connectionUsed = true
            // Stops the receive loop at its next suspension, also during a reconnection. Its
            // read in progress ends once the cancelled connection completes it.
            receiveLoopTask?.cancel()
            readState = ReadState()
            messageContinuation.finish()
            logger.debug("Network transport disconnected")
        }

        // MARK: - Sending

        /// The error a failed send throws, after logging it. Every send path (the batched
        /// large-message path on `NWConnection` and the single-send path) uses it, so they
        /// wrap the same way: `MCPError.transportError` around the `NWError`.
        static func sendFailure(_ error: NWError, logger: Logger) -> MCPError {
            logger.error(
                "Send failed",
                metadata: [
                    "error": "\(LogRedaction.error(error))",
                    "connectionLost": "\(error.isConnectionLost)",
                ])
            return MCPError.transportError(error)
        }

        private static let newlineData = Data([UInt8(ascii: "\n")])

        /// Sends data through the network connection.
        ///
        /// This sends a JSON-RPC message through the NWConnection, adding a newline
        /// delimiter to mark the end of the message. A failed send doesn't reconnect: the
        /// receive loop sees the same loss.
        ///
        /// - Parameters:
        ///   - message: The JSON-RPC message to send.
        ///   - options: Ignored: the connection has no streams per request and no headers.
        /// - Throws: ``MCPError/connectionClosed`` after ``disconnect()`` or once the
        ///   connection ended; ``MCPError/notConnected`` before ``connect()`` returns, and
        ///   while the transport reconnects after a lost connection;
        ///   ``MCPError/transportError(_:)`` wrapping the original `NWError` when sending fails.
        public func send(_ message: Data, options: TransportSendOptions) async throws {
            guard !isClosed else {
                throw MCPError.connectionClosed
            }
            guard isConnected else {
                throw MCPError.notConnected
            }

            let connection = self.connection
            let logger = self.logger
            let resumed = ResumeOnce()

            // Avoid copying large messages when appending the newline delimiter by batching
            // `message` and a static `\n` on real `NWConnection` instances.
            if message.count >= 1024, let nwConnection = connection as? NWConnection {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
                    nwConnection.batch {
                        nwConnection.send(
                            content: message,
                            contentContext: .defaultMessage,
                            isComplete: false,
                            completion: .contentProcessed { error in
                                guard let error, resumed.claim() else { return }
                                continuation.resume(throwing: Self.sendFailure(error, logger: logger))
                            })
                        nwConnection.send(
                            content: Self.newlineData,
                            contentContext: .defaultMessage,
                            isComplete: true,
                            completion: .contentProcessed { error in
                                guard resumed.claim() else { return }
                                if let error {
                                    continuation.resume(throwing: Self.sendFailure(error, logger: logger))
                                } else {
                                    continuation.resume()
                                }
                            })
                    }
                }
                return
            }

            var messageWithNewline = Data(capacity: message.count + 1)
            messageWithNewline.append(message)
            messageWithNewline.append(UInt8(ascii: "\n"))

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
                connection.send(
                    content: messageWithNewline,
                    contentContext: .defaultMessage,
                    isComplete: true,
                    completion: .contentProcessed { error in
                        guard resumed.claim() else { return }
                        if let error {
                            continuation.resume(throwing: Self.sendFailure(error, logger: logger))
                        } else {
                            continuation.resume()
                        }
                    })
            }
        }

        // MARK: - Receiving

        /// Receives data in an async sequence.
        ///
        /// This returns an AsyncThrowingStream that emits Data objects representing
        /// each JSON-RPC message received from the network connection. Every call returns
        /// the same stream; iterate it from one task only.
        ///
        /// The stream finishes with ``MCPError/connectionClosed`` when the peer closes the
        /// connection, with `internalError` when a message is longer than
        /// `maximumMessageLength`, and with `MCPError.transportError` when the connection fails
        /// and reconnection is off or doesn't succeed.
        ///
        /// - Returns: An `AsyncThrowingStream` of `Data` objects.
        public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
            return messageStream
        }

        /// Starts the detached receive loop task outside actor isolation and without inheriting
        /// caller `@TaskLocal` bindings so nothing in the task can retain `self`.
        private static func makeReceiveLoopTask(_ weakSelf: WeakTransport) -> Task<Void, Never> {
            Task.detached {
                await runReceiveLoop(weakSelf)
            }
        }

        /// Reads messages until the transport stops, deallocates, or the stream finishes,
        /// reconnecting after a lost connection when reconnection is on.
        ///
        /// Runs as a `static` function so blocking socket reads, empty-read sleeps, and
        /// reconnection backoff/dial waits never hold a strong reference to `self`.
        private static func runReceiveLoop(_ weakSelf: WeakTransport) async {
            var nextConnection: (any NetworkConnectionProtocol)?

            while !Task.isCancelled {
                let outcome: Result<Read, any Swift.Error>
                do {
                    let activeConnection: any NetworkConnectionProtocol
                    if let cached = nextConnection {
                        nextConnection = nil
                        activeConnection = cached
                    } else if let conn = await connectionForRead(weakSelf) {
                        activeConnection = conn
                    } else {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    outcome = await readOutcome(from: activeConnection)
                }

                switch await handleReadOutcome(outcome, on: weakSelf) {
                case .continueReading(let conn):
                    nextConnection = conn
                case .sleepThenContinue:
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        return
                    }
                case .reconnect(let plan):
                    guard !Task.isCancelled else { return }
                    guard let reconnected = await runReconnect(plan, on: weakSelf) else { return }
                    nextConnection = reconnected
                case .stop:
                    return
                }
            }
        }

        private static func connectionForRead(
            _ weakSelf: WeakTransport
        ) async -> (any NetworkConnectionProtocol)? {
            guard let transport = weakSelf.value else { return nil }
            return await transport.connectionForRead()
        }

        private static func handleReadOutcome(
            _ outcome: Result<Read, any Swift.Error>,
            on weakSelf: WeakTransport
        ) async -> ReadAction {
            guard let transport = weakSelf.value else { return .stop }
            return await transport.handleReadOutcome(outcome)
        }

        private static func prepareReconnectAttempt(
            on weakSelf: WeakTransport
        ) async -> StartedAttempt? {
            guard let transport = weakSelf.value else { return nil }
            return await transport.prepareReconnectAttempt()
        }

        private static func noteReconnectBackoff(on weakSelf: WeakTransport) async {
            guard let transport = weakSelf.value else { return }
            await transport.noteReconnectBackoff()
        }

        private static func completeReconnect(
            on weakSelf: WeakTransport
        ) async -> (any NetworkConnectionProtocol)? {
            guard let transport = weakSelf.value else { return nil }
            return await transport.completeReconnect()
        }

        private static func giveUpReconnect(
            lastError: NWError?,
            on weakSelf: WeakTransport
        ) async -> any Swift.Error {
            guard let transport = weakSelf.value else { return CancellationError() }
            return await transport.giveUpReconnect(lastError: lastError)
        }

        private static func failReconnect(
            with error: any Swift.Error,
            on weakSelf: WeakTransport
        ) async {
            guard let transport = weakSelf.value else { return }
            await transport.failReconnect(with: error)
        }

        /// Drives reconnection backoff and dialing without holding a strong reference to `self`,
        /// so dropping the transport while reconnecting triggers `deinit` immediately.
        private static func runReconnect(
            _ plan: ReconnectPlan,
            on weakSelf: WeakTransport
        ) async -> (any NetworkConnectionProtocol)? {
            do {
                let firstDelay = plan.reconnection.jitteredBackoffDelay(forAttempt: 1)
                if firstDelay > .zero {
                    await noteReconnectBackoff(on: weakSelf)
                    try await sleepForReconnect(firstDelay, until: plan.deadline)
                    guard !Task.isCancelled else { return nil }
                    guard ContinuousClock.now < plan.deadline else {
                        throw await giveUpReconnect(lastError: plan.initialError, on: weakSelf)
                    }
                }

                try await runDialLoop(
                    until: plan.deadline,
                    reconnection: plan.reconnection,
                    logger: plan.logger,
                    isolation: nil,
                    attemptOnce: {
                        try await awaitReconnectAttempt(
                            deadline: plan.deadline,
                            logger: plan.logger,
                            on: weakSelf
                        )
                    },
                    sleepBackoff: { delay, deadline in
                        await noteReconnectBackoff(on: weakSelf)
                        try await sleepForReconnect(delay, until: deadline)
                    },
                    giveUp: { lastError in
                        throw await giveUpReconnect(lastError: lastError, on: weakSelf)
                    }
                )
                return await completeReconnect(on: weakSelf)
            } catch {
                guard !Task.isCancelled else { return nil }
                await failReconnect(with: error, on: weakSelf)
                return nil
            }
        }

        private static func sleepForReconnect(
            _ delay: Duration,
            until deadline: ContinuousClock.Instant
        ) async throws {
            try await Task.sleep(until: min(Self.deadline(after: delay), deadline), clock: .continuous)
        }

        /// Starts a fresh reconnect connection on the actor and awaits its state updates off-actor,
        /// cancelling it immediately if the receive loop task is cancelled.
        private static func awaitReconnectAttempt(
            deadline: ContinuousClock.Instant,
            logger: Logger,
            on weakSelf: WeakTransport
        ) async throws -> AttemptOutcome {
            guard let started = await prepareReconnectAttempt(on: weakSelf) else {
                throw CancellationError()
            }
            switch started {
            case .immediate(let outcome, let connection):
                guard !Task.isCancelled else {
                    connection.cancel()
                    throw CancellationError()
                }
                if case .failed = outcome {
                    connection.cancel()
                }
                return outcome

            case .alreadyCancelled:
                throw MCPError.connectionClosed

            case .pending(let connection, let events, let continuation, let lastError):
                let outcome: AttemptOutcome
                do {
                    outcome = try await withTaskCancellationHandler {
                        try await awaitConnectionEvents(
                            connection: connection,
                            deadline: deadline,
                            logger: logger,
                            initialLastError: lastError,
                            events: events,
                            continuation: continuation,
                            stoppedError: CancellationError(),
                            isolation: nil
                        )
                    } onCancel: {
                        connection.cancel()
                        continuation.yield(.stopped)
                        continuation.finish()
                    }
                } catch {
                    connection.cancel()
                    throw error
                }
                if case .failed = outcome {
                    // Release the failed connection before backing off.
                    connection.cancel()
                }
                return outcome
            }
        }

        /// Returns the active connection if the receive loop should issue another read.
        private func connectionForRead() -> (any NetworkConnectionProtocol)? {
            guard isConnected, !isStopping, !Task.isCancelled else { return nil }
            return connection
        }

        /// Records entry into a reconnect backoff sleep for deterministic test synchronization.
        private func noteReconnectBackoff() {
            reconnectBackoffCount &+= 1
        }

        /// Replaces the used connection with a fresh one, installs its `stateUpdateHandler`, and
        /// starts it synchronously on the actor so `start(queue:)` cannot race with `cancel()`.
        private func prepareReconnectAttempt() -> StartedAttempt? {
            guard !isStopping, !Task.isCancelled else { return nil }
            if connectionUsed {
                connection.cancel()
                replaceConnection()
            }
            connectionUsed = true
            return Self.startConnectionAttempt(connection: connection, queue: queue, logger: logger)
        }

        /// Marks the transport connected after a reconnect dial becomes ready.
        private func completeReconnect() -> (any NetworkConnectionProtocol)? {
            guard !isStopping, !Task.isCancelled else {
                isReconnecting = false
                connection.cancel()
                return nil
            }
            isReconnecting = false
            isConnected = true
            readState = ReadState()
            logger.debug("Network transport reconnected")
            return connection
        }

        /// Cancels the connection and logs the timeout reason when reconnection exceeds `connectTimeout`.
        private func giveUpReconnect(lastError: NWError?) -> any Swift.Error {
            guard !isStopping else { return MCPError.connectionClosed }
            return giveUp(lastError: lastError)
        }

        /// Finishes the receive stream after reconnection fails with `error`.
        private func failReconnect(with error: any Swift.Error) {
            isReconnecting = false
            guard !isStopping else { return }
            logger.error("Reconnection failed", metadata: ["error": "\(LogRedaction.error(error))"])
            finishReceiving(throwing: (error as? MCPError) ?? MCPError.transportError(error))
        }

        /// Ends the connection for good: cancels it and finishes the receive stream with `error`.
        private func finishReceiving(throwing error: any Swift.Error) {
            isConnected = false
            isReconnecting = false
            isClosed = true
            connection.cancel()
            readState = ReadState()
            messageContinuation.finish(throwing: error)
        }

        /// Processes one completed read chunk, yielding complete messages and returning the next
        /// step for the static receive loop.
        ///
        /// Messages are delimited by newline characters. A heartbeat from a 0.12 peer is
        /// 12 bytes with no newline after it, and its timestamp can contain a newline
        /// byte, so it is consumed by length where a message would start. A message longer
        /// than `maximumMessageLength` ends the stream.
        private func handleReadOutcome(_ outcome: Result<Read, any Swift.Error>) -> ReadAction {
            let newData: Data
            let peerClosed: Bool
            switch outcome {
            case .success(.data(let data, let closed)):
                guard isConnected, !isStopping, !Task.isCancelled else { return .stop }
                newData = data
                peerClosed = closed
            case .success(.closedByPeer):
                guard !isStopping else { return .stop }
                logger.debug("Connection closed by peer")
                finishReceiving(throwing: MCPError.connectionClosed)
                return .stop
            case .failure(let error):
                guard !isStopping, !Task.isCancelled else { return .stop }
                let lost = (error as? NWError)?.isConnectionLost ?? false
                logger.error(
                    lost ? "Connection lost" : "Receive failed", metadata: ["error": "\(LogRedaction.error(error))"])
                readState = ReadState()
                guard reconnection.isEnabled else {
                    finishReceiving(throwing: MCPError.transportError(error))
                    return .stop
                }
                isConnected = false
                isReconnecting = true
                connection.cancel()
                let deadline = Self.deadline(after: connectTimeout)
                logger.warning("Connection lost; reconnecting", metadata: ["error": "\(LogRedaction.error(error))"])
                return .reconnect(
                    ReconnectPlan(
                        deadline: deadline,
                        initialError: error as? NWError,
                        reconnection: reconnection,
                        logger: logger
                    )
                )
            }

            // An empty read without an error or a close. The real NWConnection delivers one,
            // with minimumIncompleteLength: 1, only for an empty message on a message
            // protocol; the mock does while idle.
            if newData.isEmpty && !peerClosed {
                readState.consecutiveEmptyReads += 1
                if readState.consecutiveEmptyReads >= Self.maxConsecutiveEmptyReads {
                    logger.warning(
                        "Multiple consecutive empty reads (\(readState.consecutiveEmptyReads)), possible connection issue"
                    )
                    if connection.state != .ready {
                        logger.warning("Connection no longer ready, exiting receive loop")
                        finishReceiving(throwing: MCPError.connectionClosed)
                        return .stop
                    }
                }
                return .sleepThenContinue
            }

            readState.consecutiveEmptyReads = 0
            readState.buffer.append(newData)

            // Process complete messages and heartbeats. A read can start or end anywhere
            // in the byte stream, so a heartbeat is recognized only where a message would
            // start: at the start of the stream, after a message, or after a heartbeat.
            // A message never starts with the magic bytes: JSON text starts with `{`, `[`
            // or whitespace. A line that does is framed by its newline like a message,
            // unless it passes for a heartbeat (see `Heartbeat.isAtStart(of:)`).
            var tooLong = false
            while !readState.buffer.isEmpty {
                if Heartbeat.mayStart(readState.buffer) {
                    // Wait for the rest of the heartbeat.
                    guard readState.buffer.count >= Heartbeat.encodedLength else { break }
                    if Heartbeat.isAtStart(of: readState.buffer) {
                        readState.buffer = readState.buffer.dropFirst(Heartbeat.encodedLength)
                        readState.searched = 0
                        // The skip keeps 0.12 peers, which send heartbeats by default,
                        // working. Remove it in 2.0.
                        logger.debug("Skipped a heartbeat frame from a 0.12 peer")
                        continue
                    }
                }

                let unsearched = readState.buffer[(readState.buffer.startIndex + readState.searched)...]
                guard let newlineIndex = unsearched.firstByteIndex(of: UInt8(ascii: "\n")) else {
                    searchedByteCount &+= unsearched.count
                    readState.searched = readState.buffer.count
                    break
                }
                searchedByteCount &+= newlineIndex + 1 - unsearched.startIndex
                let messageLength = newlineIndex - readState.buffer.startIndex

                guard messageLength <= maximumMessageLength else {
                    tooLong = true
                    break
                }

                let message: Data
                if newlineIndex + 1 == readState.buffer.endIndex {
                    if readState.buffer.startIndex == 0 {
                        // Common case: trim trailing '\n' in place and hand off without copying.
                        readState.buffer.removeLast()
                        message = readState.buffer
                    } else {
                        message = Data(readState.buffer[..<newlineIndex])
                    }
                    // Reset to a fresh empty `Data` so `startIndex` returns to 0 and releases
                    // any backing storage retained by a trailing slice.
                    readState.buffer = Data()
                } else {
                    message = Data(readState.buffer[..<newlineIndex])
                    readState.buffer = readState.buffer[(newlineIndex + 1)...]
                }
                readState.searched = 0

                if !message.isEmpty {
                    logger.debug(
                        "Message received", metadata: ["size": "\(message.count)"])
                    messageContinuation.yield(message)
                }
            }
            // A message over the limit, or the unterminated start of one, ends the stream
            // and releases the connection instead of growing the buffer without bound or
            // skipping to the next line. It never reconnects.
            if tooLong || readState.buffer.count > maximumMessageLength {
                logger.error(
                    "Received a message longer than the limit",
                    metadata: ["limit": "\(maximumMessageLength)"])
                finishReceiving(
                    throwing: MCPError.internalError(
                        Self.messageTooLong(limit: maximumMessageLength)))
                return .stop
            }
            // Slicing only moves startIndex, and the next append grows the same
            // storage, so drop the consumed prefix.
            if readState.buffer.startIndex != 0 {
                readState.buffer = readState.buffer.isEmpty ? Data() : Data(readState.buffer)
            }
            receiveBufferSpan = readState.buffer.endIndex

            // A graceful close after the peer's last bytes: deliver them, then finish.
            if peerClosed {
                logger.debug("Connection closed by peer")
                finishReceiving(throwing: MCPError.connectionClosed)
                return .stop
            }

            return .continueReading(connection)
        }

        /// Reads the next chunk from `connection`.
        ///
        /// The peer has closed the connection when the chunk completes a final context: on TCP,
        /// the one context of the stream completes at the peer's FIN. On a protocol with a
        /// context per message, such as UDP or WebSocket, `isComplete` ends each message and
        /// the context isn't final, so reading goes on.
        private static func readOutcome(
            from connection: any NetworkConnectionProtocol
        ) async -> Result<Read, any Swift.Error> {
            let resumed = ResumeOnce()
            return await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<Read, any Swift.Error>, Never>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: Self.readLength) {
                    content, context, isComplete, error in
                    guard resumed.claim() else { return }
                    // A completion without a context has no message boundary to report, so
                    // `isComplete` there can only be the end of the connection.
                    let peerClosed = isComplete && (context?.isFinal ?? true)
                    if let error {
                        continuation.resume(returning: .failure(error))
                    } else if let content, !content.isEmpty {
                        continuation.resume(returning: .success(.data(content, peerClosed: peerClosed)))
                    } else if peerClosed {
                        continuation.resume(returning: .success(.closedByPeer))
                    } else {
                        continuation.resume(returning: .success(.data(Data(), peerClosed: false)))
                    }
                }
            }
        }
    }

    /// Resumes a continuation at most once, from any thread.
    private final class ResumeOnce: Sendable {
        private let resumed = Mutex(false)

        /// Returns `true` the first time only.
        func claim() -> Bool {
            resumed.withLock { resumed in
                defer { resumed = true }
                return !resumed
            }
        }
    }

    extension NWError {
        /// Whether this error shows the connection was lost: reset by the peer, or no longer
        /// connected.
        fileprivate var isConnectionLost: Bool {
            guard case .posix(let code) = self else { return false }
            return code == .ECONNRESET || code == .ENOTCONN
        }
    }

    extension NetworkTransport: HeaderlessTransport {}
#endif
