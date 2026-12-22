import Foundation
import Logging
import Synchronization

/// An in-memory transport implementation for direct communication within the same process.
///
/// - Example:
///   ```swift
///   // Create a connected pair of transports
///   let (clientTransport, serverTransport) = InMemoryTransport.makePair()
///
///   // Use with server and client (start the server before connecting the client)
///   let server = Server(name: "MyServer", version: "1.0.0")
///   let client = Client(name: "MyApp", version: "1.0.0")
///
///   try await server.start(transport: serverTransport)
///   try await client.connect(transport: clientTransport)
///   ```
public actor InMemoryTransport: Transport {
    private enum Side: Sendable {
        case client
        case server

        var peer: Side {
            switch self {
            case .client: .server
            case .server: .client
            }
        }
    }

    /// Shared channel state owned by both ends of a pair so neither transport retains the other.
    ///
    /// Dropping both transports without calling ``disconnect()`` immediately releases both actors
    /// and this channel, whose `deinit` finishes both continuations and frees buffered messages.
    /// Dropping only one unconnected end keeps the channel open so the surviving end can still
    /// connect and run; dropping a connected end closes the pair for the surviving peer.
    private final class PairChannel: Sendable {
        struct Endpoint {
            var isConnected = false
            var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation?
            let logger: Logger
        }

        struct State {
            var isClosed = false
            var client: Endpoint
            var server: Endpoint

            subscript(side: Side) -> Endpoint {
                get {
                    switch side {
                    case .client: client
                    case .server: server
                    }
                }
                set {
                    switch side {
                    case .client: client = newValue
                    case .server: server = newValue
                    }
                }
            }
        }

        enum ConnectOutcome {
            case connected
            case alreadyConnected
            case closed
        }

        enum SendOutcome {
            case delivered(peerLogger: Logger)
            case peerNotConnected(peerLogger: Logger)
            case closed(peerDisconnected: Bool)
            case notConnected
        }

        private let state: Mutex<State>

        init(
            clientContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation,
            clientLogger: Logger,
            serverContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation,
            serverLogger: Logger
        ) {
            self.state = Mutex(
                State(
                    client: Endpoint(continuation: clientContinuation, logger: clientLogger),
                    server: Endpoint(continuation: serverContinuation, logger: serverLogger)
                )
            )
        }

        deinit {
            state.withLock { s in
                let client = s.client.continuation
                let server = s.server.continuation
                s.client.continuation = nil
                s.server.continuation = nil
                client?.finish()
                server?.finish()
            }
        }

        func connect(side: Side) -> ConnectOutcome {
            state.withLock { s in
                if s[side].isConnected {
                    return .alreadyConnected
                }
                if s.isClosed {
                    return .closed
                }
                s[side].isConnected = true
                return .connected
            }
        }

        /// Enqueues `data` on the peer's stream while holding `state`'s lock so delivery is
        /// strictly linearized with ``close(initiator:)`` (no `onTermination` handler is installed
        /// on these streams, so `yield` cannot re-enter `PairChannel`).
        func send(_ data: Data, from side: Side) -> SendOutcome {
            state.withLock { s in
                if s.isClosed {
                    return .closed(peerDisconnected: false)
                }
                guard s[side].isConnected else {
                    return .notConnected
                }
                let peerSide = side.peer
                guard s[peerSide].isConnected else {
                    return .peerNotConnected(peerLogger: s[peerSide].logger)
                }
                guard let peerContinuation = s[peerSide].continuation else {
                    _ = Self.closeLocked(&s, initiator: peerSide)
                    return .closed(peerDisconnected: true)
                }
                switch peerContinuation.yield(data) {
                case .enqueued, .dropped:
                    return .delivered(peerLogger: s[peerSide].logger)
                case .terminated:
                    _ = Self.closeLocked(&s, initiator: peerSide)
                    return .closed(peerDisconnected: true)
                @unknown default:
                    return .delivered(peerLogger: s[peerSide].logger)
                }
            }
        }

        private static func closeLocked(_ s: inout State, initiator: Side) -> Logger {
            s.isClosed = true
            s.client.isConnected = false
            s.server.isConnected = false
            let peerSide = initiator.peer
            let own = s[initiator].continuation
            let peer = s[peerSide].continuation
            let peerLogger = s[peerSide].logger
            s[initiator].continuation = nil
            s[peerSide].continuation = nil
            own?.finish()
            peer?.finish(throwing: MCPError.connectionClosed)
            return peerLogger
        }

        /// Closes both ends under `state`'s lock so no concurrent ``disconnect()`` can return
        /// before its own `receive()` stream is finished.
        func close(initiator: Side) -> Logger? {
            state.withLock { s in
                guard !s.isClosed else { return nil }
                return Self.closeLocked(&s, initiator: initiator)
            }
        }

        /// Handles one transport deallocating without calling ``disconnect()``.
        ///
        /// If the dropped end was connected, closes the pair so the surviving peer's `receive()`
        /// terminates with ``MCPError/connectionClosed`` and buffered payloads are freed, returning
        /// the peer's logger so the caller can log disconnection outside the lock. If it was never
        /// connected (e.g., `let (_, server) = InMemoryTransport.makePair()`), finishes only the
        /// dropped side's continuation while leaving the surviving end usable.
        func endpointDeallocated(side: Side) -> Logger? {
            state.withLock { s in
                guard !s.isClosed else { return nil }
                if s[side].isConnected {
                    return Self.closeLocked(&s, initiator: side)
                } else {
                    let own = s[side].continuation
                    s[side].continuation = nil
                    own?.finish()
                    return nil
                }
            }
        }
    }

    private enum Backing {
        case paired(PairChannel, Side)
        case unpaired(continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation, isClosed: Bool)
    }

    /// Logger instance for transport-related events
    public nonisolated let logger: Logger

    private var backing: Backing

    /// The stream ``receive()`` returns. It buffers messages that arrive
    /// before anyone reads it.
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>

    /// Creates a new in-memory transport
    ///
    /// - Parameter logger: Optional logger instance for transport events
    init(logger: Logger? = nil) {
        let resolvedLogger =
            logger
            ?? Logger(
                label: "mcp.transport.in-memory",
                factory: { _ in SwiftLogNoOpLogHandler() }
            )
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.logger = resolvedLogger
        self.backing = .unpaired(continuation: continuation, isClosed: false)
        self.messageStream = stream
    }

    private init(
        resolvedLogger: Logger,
        stream: AsyncThrowingStream<Data, Swift.Error>,
        channel: PairChannel,
        side: Side
    ) {
        self.logger = resolvedLogger
        self.backing = .paired(channel, side)
        self.messageStream = stream
    }

    deinit {
        switch backing {
        case .paired(let channel, let side):
            if let peerLogger = channel.endpointDeallocated(side: side) {
                peerLogger.info("Peer transport disconnected")
            }
        case .unpaired(let continuation, _):
            continuation.finish()
        }
    }

    /// Creates a connected pair of in-memory transports.
    ///
    /// This is the recommended way to create transports for client-server communication
    /// within the same process. The returned transports are already paired and ready
    /// to be connected.
    ///
    /// - Parameter logger: Optional logger instance shared by both transports.
    /// - Returns: A tuple of `(client, server)` transports ready for use.
    public static func makePair(
        logger: Logger? = nil
    ) -> (client: InMemoryTransport, server: InMemoryTransport) {
        let clientLogger: Logger
        let serverLogger: Logger

        if let providedLogger = logger {
            // If a logger is provided, use it directly for both transports
            clientLogger = providedLogger
            serverLogger = providedLogger
        } else {
            // Create default loggers with appropriate labels
            clientLogger = Logger(
                label: "mcp.transport.in-memory.client",
                factory: { _ in SwiftLogNoOpLogHandler() }
            )
            serverLogger = Logger(
                label: "mcp.transport.in-memory.server",
                factory: { _ in SwiftLogNoOpLogHandler() }
            )
        }

        let (clientStream, clientContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let (serverStream, serverContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let channel = PairChannel(
            clientContinuation: clientContinuation,
            clientLogger: clientLogger,
            serverContinuation: serverContinuation,
            serverLogger: serverLogger
        )

        let clientTransport = InMemoryTransport(
            resolvedLogger: clientLogger,
            stream: clientStream,
            channel: channel,
            side: .client
        )
        let serverTransport = InMemoryTransport(
            resolvedLogger: serverLogger,
            stream: serverStream,
            channel: channel,
            side: .server
        )

        return (clientTransport, serverTransport)
    }

    /// Renamed to ``makePair(logger:)``.
    @available(*, unavailable, renamed: "makePair(logger:)")
    public static func createConnectedPair(
        logger: Logger? = nil
    ) async -> (client: InMemoryTransport, server: InMemoryTransport) {
        fatalError()
    }

    private func requirePaired() throws -> (PairChannel, Side) {
        switch backing {
        case .paired(let channel, let side):
            return (channel, side)
        case .unpaired(_, let isClosed):
            throw isClosed ? MCPError.connectionClosed : MCPError.notConnected
        }
    }

    /// Establishes connection with the transport.
    ///
    /// For in-memory transports, this validates that the transport is properly
    /// paired. Messages the peer sends before this are dropped.
    ///
    /// - Throws: ``MCPError/alreadyConnected`` when the transport is already
    ///   connected, ``MCPError/connectionClosed`` after ``disconnect()`` or peer
    ///   disconnection, or ``MCPError/notConnected`` when the transport is not paired.
    public func connect() async throws {
        let (channel, side) = try requirePaired()

        switch channel.connect(side: side) {
        case .alreadyConnected:
            throw MCPError.alreadyConnected
        case .closed:
            throw MCPError.connectionClosed
        case .connected:
            logger.info("Transport connected successfully")
        }
    }

    /// Disconnects from the transport.
    ///
    /// This finishes the message stream and marks the transport as closed. It
    /// also closes the paired transport, connected or not: its stream finishes
    /// with ``MCPError/connectionClosed``, and its sends throw that error.
    /// Calling it again, or before ``connect()``, leaves the transport closed.
    public func disconnect() async {
        switch backing {
        case .unpaired(let continuation, let isClosed):
            guard !isClosed else { return }
            backing = .unpaired(continuation: continuation, isClosed: true)
            continuation.finish()
            logger.info("Transport disconnected")
        case .paired(let channel, let side):
            guard let peerLogger = channel.close(initiator: side) else { return }
            peerLogger.info("Peer transport disconnected")
            logger.info("Transport disconnected")
        }
    }

    /// Sends a message to the paired transport.
    ///
    /// Messages are delivered directly to the paired transport's receive queue
    /// without any additional encoding or framing. `options` are ignored.
    ///
    /// - Parameters:
    ///   - data: The message data to send.
    ///   - options: Ignored: the transport has no streams per request and no headers.
    /// - Throws: ``MCPError/connectionClosed`` after ``disconnect()`` or once
    ///   the peer disconnected; ``MCPError/notConnected`` before ``connect()``
    ///   or when the transport is not paired.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        let (channel, side) = try requirePaired()

        switch channel.send(data, from: side) {
        case .closed(let peerDisconnected):
            if peerDisconnected {
                logger.info("Peer transport disconnected")
            }
            throw MCPError.connectionClosed
        case .notConnected:
            throw MCPError.notConnected
        case .peerNotConnected(let peerLogger):
            logger.debug("Sending message", metadata: ["size": "\(data.count)"])
            peerLogger.warning("Received message while disconnected")
        case .delivered(let peerLogger):
            logger.debug("Sending message", metadata: ["size": "\(data.count)"])
            peerLogger.debug("Message received", metadata: ["size": "\(data.count)"])
        }
    }

    /// Receives messages from the paired transport.
    ///
    /// Every call returns the same stream, which buffers the messages that
    /// arrive before it is read; iterate it from one task only. It finishes at
    /// ``disconnect()``, and with ``MCPError/connectionClosed`` when the peer
    /// disconnects.
    ///
    /// - Returns: An `AsyncThrowingStream` of `Data` objects representing messages.
    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        messageStream
    }
}

extension InMemoryTransport: HeaderlessTransport {}
