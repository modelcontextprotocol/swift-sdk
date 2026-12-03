import Foundation
import Logging

/// An in-memory transport implementation for direct communication within the same process.
///
/// - Example:
///   ```swift
///   // Create a connected pair of transports
///   let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
///
///   // Use with client and server
///   let client = Client(name: "MyApp", version: "1.0.0")
///   let server = Server(name: "MyServer", version: "1.0.0")
///
///   try await client.connect(transport: clientTransport)
///   try await server.start(transport: serverTransport)
///   ```
public actor InMemoryTransport: Transport {
    /// Logger instance for transport-related events
    public nonisolated let logger: Logger

    private var isConnected = false
    /// Whether ``disconnect()`` ran or the peer disconnected: the transport
    /// cannot connect again.
    private var isClosed = false
    private var pairedTransport: InMemoryTransport?

    /// The stream ``receive()`` returns. It buffers messages that arrive
    /// before anyone reads it.
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    /// Creates a new in-memory transport
    ///
    /// - Parameter logger: Optional logger instance for transport events
    public init(logger: Logger? = nil) {
        self.logger =
            logger
            ?? Logger(
                label: "mcp.transport.in-memory",
                factory: { _ in SwiftLogNoOpLogHandler() }
            )
        (messageStream, messageContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    }

    /// Creates a connected pair of in-memory transports
    ///
    /// This is the recommended way to create transports for client-server communication
    /// within the same process. The returned transports are already paired and ready
    /// to be connected.
    ///
    /// - Parameter logger: Optional logger instance shared by both transports
    /// - Returns: A tuple of (clientTransport, serverTransport) ready for use
    public static func createConnectedPair(
        logger: Logger? = nil
    ) async -> (client: InMemoryTransport, server: InMemoryTransport) {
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

        let clientTransport = InMemoryTransport(logger: clientLogger)
        let serverTransport = InMemoryTransport(logger: serverLogger)

        // Perform pairing
        await clientTransport.pair(with: serverTransport)
        await serverTransport.pair(with: clientTransport)

        return (clientTransport, serverTransport)
    }

    /// Pairs this transport with another for bidirectional communication
    ///
    /// - Parameter other: The transport to pair with
    /// - Important: This method should typically not be called directly.
    ///   Use `createConnectedPair()` instead.
    private func pair(with other: InMemoryTransport) {
        self.pairedTransport = other
    }

    /// Establishes connection with the transport
    ///
    /// For in-memory transports, this validates that the transport is properly
    /// paired. Messages the peer sends before this are dropped.
    ///
    /// - Throws: `MCPError.internalError` if the transport is not paired, is
    ///   already connected, or was disconnected.
    public func connect() async throws {
        guard !isConnected else {
            throw MCPError.internalError("Transport already connected")
        }
        guard !isClosed else {
            throw MCPError.internalError("Transport disconnected; create a new transport to reconnect")
        }

        guard pairedTransport != nil else {
            throw MCPError.internalError(
                "Transport not paired. Use createConnectedPair() to create paired transports.")
        }

        isConnected = true
        logger.info("Transport connected successfully")
    }

    /// Disconnects from the transport
    ///
    /// This finishes the message stream and marks the transport as closed. It
    /// also closes the paired transport, connected or not: its stream finishes
    /// with ``MCPError/connectionClosed``, and its sends throw that error.
    /// Calling it again, or before ``connect()``, leaves the transport closed.
    public func disconnect() async {
        guard !isClosed else { return }
        isConnected = false
        isClosed = true
        let paired = pairedTransport
        pairedTransport = nil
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
        pairedTransport = nil
        guard !isClosed else { return }
        messageContinuation.finish(throwing: MCPError.connectionClosed)
        isConnected = false
        isClosed = true
        logger.info("Peer transport disconnected")
    }

    /// Sends a message to the paired transport
    ///
    /// Messages are delivered directly to the paired transport's receive queue
    /// without any additional encoding or framing. `options` are ignored.
    ///
    /// - Parameters:
    ///   - data: The message data to send
    ///   - options: Ignored: the transport has no streams per request and no headers.
    /// - Throws: ``MCPError/connectionClosed`` after ``disconnect()`` or once
    ///   the peer disconnected; `MCPError.internalError` before ``connect()``.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        guard !isClosed else {
            throw MCPError.connectionClosed
        }
        guard isConnected else {
            throw MCPError.internalError("Transport not connected")
        }

        guard let paired = pairedTransport else {
            throw MCPError.internalError("No paired transport")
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

    /// Receives messages from the paired transport
    ///
    /// Every call returns the same stream, which buffers the messages that
    /// arrive before it is read; iterate it from one task only. It finishes at
    /// ``disconnect()``, and with ``MCPError/connectionClosed`` when the peer
    /// disconnects.
    ///
    /// - Returns: An AsyncThrowingStream of Data objects representing messages
    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        messageStream
    }
}
