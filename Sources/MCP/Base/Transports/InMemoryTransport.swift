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
    /// Holds the paired transport so ``makePair(logger:)`` can wire both ends synchronously
    /// while ``disconnect()`` and ``handlePeerDisconnection()`` still break the cycle.
    private final class PeerLink: Sendable {
        private let storage = Mutex<InMemoryTransport?>(nil)

        var peer: InMemoryTransport? {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }

        func take() -> InMemoryTransport? {
            storage.withLock { peer in
                defer { peer = nil }
                return peer
            }
        }
    }

    /// Logger instance for transport-related events
    public nonisolated let logger: Logger

    private var isConnected = false
    /// Whether ``disconnect()`` ran or the peer disconnected: the transport
    /// cannot connect again.
    private var isClosed = false
    private nonisolated let link = PeerLink()

    /// The stream ``receive()`` returns. It buffers messages that arrive
    /// before anyone reads it.
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    /// Creates a new in-memory transport
    ///
    /// - Parameter logger: Optional logger instance for transport events
    init(logger: Logger? = nil) {
        self.init(
            resolvedLogger: logger
                ?? Logger(
                    label: "mcp.transport.in-memory",
                    factory: { _ in SwiftLogNoOpLogHandler() }
                )
        )
    }

    private init(resolvedLogger: Logger) {
        self.logger = resolvedLogger
        (messageStream, messageContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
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

        let clientTransport = InMemoryTransport(resolvedLogger: clientLogger)
        let serverTransport = InMemoryTransport(resolvedLogger: serverLogger)

        clientTransport.link.peer = serverTransport
        serverTransport.link.peer = clientTransport

        return (clientTransport, serverTransport)
    }

    /// Renamed to ``makePair(logger:)``.
    @available(*, unavailable, renamed: "makePair(logger:)")
    public static func createConnectedPair(
        logger: Logger? = nil
    ) async -> (client: InMemoryTransport, server: InMemoryTransport) {
        fatalError()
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
        guard !isConnected else {
            throw MCPError.alreadyConnected
        }
        guard !isClosed else {
            throw MCPError.connectionClosed
        }

        guard link.peer != nil else {
            throw MCPError.notConnected
        }

        isConnected = true
        logger.info("Transport connected successfully")
    }

    /// Disconnects from the transport.
    ///
    /// This finishes the message stream and marks the transport as closed. It
    /// also closes the paired transport, connected or not: its stream finishes
    /// with ``MCPError/connectionClosed``, and its sends throw that error.
    /// Calling it again, or before ``connect()``, leaves the transport closed.
    public func disconnect() async {
        guard !isClosed else { return }
        isConnected = false
        isClosed = true
        let paired = link.take()
        messageContinuation.finish()

        // Notify paired transport of disconnection
        if let paired {
            await paired.handlePeerDisconnection()
        }

        logger.info("Transport disconnected")
    }

    /// Handles disconnection from the paired transport, also before this
    /// transport connected: the pair is closed for good.
    private func handlePeerDisconnection() {
        link.peer = nil
        guard !isClosed else { return }
        messageContinuation.finish(throwing: MCPError.connectionClosed)
        isConnected = false
        isClosed = true
        logger.info("Peer transport disconnected")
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
        guard !isClosed else {
            throw MCPError.connectionClosed
        }
        guard isConnected else {
            throw MCPError.notConnected
        }

        guard let paired = link.peer else {
            throw MCPError.notConnected
        }

        logger.debug("Sending message", metadata: ["size": "\(data.count)"])

        // Deliver message to paired transport
        await paired.deliverMessage(data)
    }

    /// Delivers a message from the paired transport
    private func deliverMessage(_ data: Data) {
        guard isConnected else {
            logger.warning("Received message while disconnected")
            return
        }

        logger.debug("Message received", metadata: ["size": "\(data.count)"])
        messageContinuation.yield(data)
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
