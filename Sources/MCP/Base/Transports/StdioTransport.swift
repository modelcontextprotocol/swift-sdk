import Logging

import struct Foundation.Data

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

// Import for specific low-level operations not yet in Swift System
#if canImport(Darwin)
    import Darwin.POSIX
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    /// An implementation of the MCP stdio transport protocol.
    ///
    /// This transport implements the [stdio transport](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#stdio)
    /// specification from the Model Context Protocol.
    ///
    /// The stdio transport works by:
    /// - Reading JSON-RPC messages from standard input
    /// - Writing JSON-RPC messages to standard output
    /// - Using newline characters as message delimiters
    /// - Supporting non-blocking I/O operations
    ///
    /// This transport is the recommended option for most MCP applications due to its
    /// simplicity and broad platform support.
    ///
    /// A received message longer than 16 MiB ends the receive stream with `internalError`,
    /// so a peer that never ends its line cannot grow the read buffer without bound.
    /// The limit is fixed, as it is for an SSE line on `HTTPClientTransport`: no setting
    /// raises or removes it.
    ///
    /// - Important: This transport is available on Apple platforms and Linux distributions with glibc
    ///   (Ubuntu, Debian, Fedora, CentOS, RHEL).
    ///
    /// ## Example Usage
    ///
    /// ```swift
    /// import MCP
    ///
    /// // Initialize the client
    /// let client = Client(name: "MyApp", version: "1.0.0")
    ///
    /// // Create a transport and connect
    /// let transport = StdioTransport()
    /// try await client.connect(transport: transport)
    /// ```
    public actor StdioTransport: Transport {
        private let input: FileDescriptor
        private let output: FileDescriptor
        /// Logger instance for transport-related events
        public nonisolated let logger: Logger

        private var isConnected = false
        private var readTask: Task<Void, Never>?
        private var disconnectTask: Task<Void, Never>?
        /// The sends in progress, including those waiting for their turn. Tests wait on it.
        private(set) var activeSends = 0
        private var sendsDrained: CheckedContinuation<Void, Never>?
        /// Whether a send holds the output. A send can suspend mid-frame on `EAGAIN`, so
        /// the others wait in `sendWaiters`, oldest first, and are handed the output in turn.
        private var isSending = false
        private var sendWaiters: [(id: UInt64, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        private var nextSendWaiterID: UInt64 = 0
        private let messageStream: AsyncThrowingStream<Data, Swift.Error>
        private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
        private struct DescriptorState {
            let flags: CInt
            let device: UInt64
            let inode: UInt64
        }
        private var inputState: DescriptorState?
        private var outputState: DescriptorState?
        /// The bytes the read buffer's storage spans after the last read was parsed: the
        /// unparsed remainder, plus any consumed prefix still held. Tests check it stays bounded.
        private(set) var receiveBufferSpan = 0
        /// The bytes the read loop has searched for a newline. Tests check that a message read
        /// in many pieces is searched once, not again with each read.
        private(set) var searchedByteCount = 0

        /// The most bytes a received message may hold: the limit of one SSE line in
        /// `HTTPClientTransport`. A longer message ends the receive stream.
        static let maxMessageLength = ServerSentEventParser.maxLineLength

        /// The error of a received message longer than `maxMessageLength`.
        static let messageTooLong = "Message longer than 16 MiB"

        /// Creates a new stdio transport with the specified file descriptors
        ///
        /// - Parameters:
        ///   - input: File descriptor for reading (defaults to standard input)
        ///   - output: File descriptor for writing (defaults to standard output)
        ///   - logger: Optional logger instance for transport events
        public init(
            input: FileDescriptor = FileDescriptor.standardInput,
            output: FileDescriptor = FileDescriptor.standardOutput,
            logger: Logger? = nil
        ) {
            self.input = input
            self.output = output
            self.logger =
                logger
                ?? Logger(
                    label: "mcp.transport.stdio",
                    factory: { _ in SwiftLogNoOpLogHandler() })

            // Create message stream
            var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
            self.messageStream = AsyncThrowingStream { continuation = $0 }
            self.messageContinuation = continuation
        }

        /// Establishes connection with the transport
        ///
        /// This method configures the file descriptors for non-blocking I/O
        /// and starts the background message reading loop.
        ///
        /// - Throws: Error if the file descriptors cannot be configured
        public func connect() async throws {
            await disconnectTask?.value
            guard !isConnected else { return }

            // Set non-blocking mode
            let originalInputState = try setNonBlocking(fileDescriptor: input)
            do {
                outputState = try setNonBlocking(fileDescriptor: output)
            } catch {
                restoreFlags(originalInputState, for: input)
                throw error
            }
            inputState = originalInputState

            isConnected = true
            logger.debug("Transport connected successfully")

            // Start reading loop in background
            readTask = Task {
                await readLoop()
            }
        }

        /// Configures a file descriptor for non-blocking I/O
        ///
        /// - Parameter fileDescriptor: The file descriptor to configure
        /// - Throws: Error if the operation fails
        private func setNonBlocking(fileDescriptor: FileDescriptor) throws -> DescriptorState {
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                // Get current flags
                let flags = fcntl(fileDescriptor.rawValue, F_GETFL)
                guard flags >= 0 else {
                    throw MCPError.transportError(Errno(rawValue: CInt(errno)))
                }
                var status = stat()
                guard fstat(fileDescriptor.rawValue, &status) == 0 else {
                    throw MCPError.transportError(Errno(rawValue: CInt(errno)))
                }

                // Set non-blocking flag
                let result = fcntl(fileDescriptor.rawValue, F_SETFL, flags | O_NONBLOCK)
                guard result >= 0 else {
                    throw MCPError.transportError(Errno(rawValue: CInt(errno)))
                }
                return DescriptorState(
                    flags: flags, device: UInt64(truncatingIfNeeded: status.st_dev),
                    inode: UInt64(truncatingIfNeeded: status.st_ino))
            #else
                // For platforms where non-blocking operations aren't supported
                throw MCPError.internalError(
                    "Setting non-blocking mode not supported on this platform")
            #endif
        }

        private func restoreFlags(_ state: DescriptorState, for fileDescriptor: FileDescriptor) {
            guard state.flags & O_NONBLOCK == 0 else { return }
            var status = stat()
            guard fstat(fileDescriptor.rawValue, &status) == 0,
                UInt64(truncatingIfNeeded: status.st_dev) == state.device,
                UInt64(truncatingIfNeeded: status.st_ino) == state.inode
            else { return }
            let currentFlags = fcntl(fileDescriptor.rawValue, F_GETFL)
            guard currentFlags >= 0 else { return }
            if fcntl(fileDescriptor.rawValue, F_SETFL, currentFlags & ~O_NONBLOCK) < 0 {
                logger.warning("Failed to restore file descriptor blocking mode")
            }
        }

        /// Continuous loop that reads and processes incoming messages
        ///
        /// This method runs in the background while the transport is connected,
        /// parsing complete messages delimited by newlines and yielding them
        /// to the message stream. A message longer than `maxMessageLength`
        /// ends the stream with `internalError`.
        private func readLoop() async {
            let bufferSize = 4096
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            var pendingData = Data()
            // The bytes at the start of `pendingData` already searched for a newline, so each
            // read searches only the bytes it added.
            var searched = 0
            var failure: MCPError?

            while isConnected && !Task.isCancelled {
                do {
                    let bytesRead = try buffer.withUnsafeMutableBufferPointer { pointer in
                        try input.read(into: UnsafeMutableRawBufferPointer(pointer))
                    }

                    if bytesRead == 0 {
                        logger.notice("EOF received")
                        break
                    }

                    pendingData.append(Data(buffer[..<bytesRead]))

                    // Process complete messages
                    var tooLong = false
                    while true {
                        let unsearched = pendingData[(pendingData.startIndex + searched)...]
                        guard let newlineIndex = unsearched.firstIndex(of: UInt8(ascii: "\n")) else {
                            searchedByteCount &+= unsearched.count
                            searched = pendingData.count
                            break
                        }
                        searchedByteCount &+= newlineIndex + 1 - unsearched.startIndex
                        let messageData = pendingData[..<newlineIndex]
                        pendingData = pendingData[(newlineIndex + 1)...]
                        searched = 0

                        guard messageData.count <= Self.maxMessageLength else {
                            tooLong = true
                            break
                        }
                        if !messageData.isEmpty {
                            logger.trace(
                                "Message received", metadata: ["size": "\(messageData.count)"])
                            messageContinuation.yield(Data(messageData))
                        }
                    }
                    // A message over the limit, or the start of one, ends the stream instead of
                    // growing the buffer without bound.
                    if tooLong || pendingData.count > Self.maxMessageLength {
                        logger.error(
                            "Received a message longer than the limit",
                            metadata: ["limit": "\(Self.maxMessageLength)"])
                        failure = .internalError(Self.messageTooLong)
                        break
                    }
                    // Slicing only moves startIndex, and the next append grows the same
                    // storage, so drop the consumed prefix.
                    if pendingData.startIndex != 0 {
                        pendingData = pendingData.isEmpty ? Data() : Data(pendingData)
                    }
                    receiveBufferSpan = pendingData.endIndex
                } catch let error where MCPError.isResourceTemporarilyUnavailable(error) {
                    try? await Task.sleep(for: .milliseconds(10))
                    continue
                } catch {
                    if !Task.isCancelled {
                        logger.error("Read error occurred", metadata: ["error": "\(error)"])
                    }
                    break
                }
            }

            if let failure {
                messageContinuation.finish(throwing: failure)
            } else {
                messageContinuation.finish()
            }
        }

        /// Disconnects from the transport
        ///
        /// This stops the message reading loop and releases associated resources.
        public func disconnect() async {
            if let disconnectTask {
                await disconnectTask.value
                return
            }
            guard isConnected else { return }
            isConnected = false
            let read = readTask
            read?.cancel()
            let cleanup = Task {
                await read?.value
                if activeSends > 0 {
                    await withCheckedContinuation { continuation in
                        sendsDrained = continuation
                    }
                }
                if let inputState { restoreFlags(inputState, for: input) }
                if let outputState { restoreFlags(outputState, for: output) }
                inputState = nil
                outputState = nil
                readTask = nil
                messageContinuation.finish()
            }
            disconnectTask = cleanup
            await cleanup.value
            disconnectTask = nil
            logger.debug("Transport disconnected")
        }

        /// Sends a message over the transport.
        ///
        /// This method supports sending both individual JSON-RPC messages and JSON-RPC batches.
        /// Batches should be encoded as a JSON array containing multiple request/notification objects
        /// according to the JSON-RPC 2.0 specification.
        ///
        /// Concurrent sends write their messages one at a time, in the order they were called.
        /// Once a send has written part of its message, it finishes the message even if its
        /// task is cancelled, so the next message doesn't continue a partial line. If the peer
        /// stops reading but keeps the pipe open, only ``disconnect()`` ends such a send.
        ///
        /// - Parameter message: The message data to send (without a trailing newline)
        /// - Throws: Error if the message cannot be sent, or `CancellationError` if the task is
        ///   cancelled while the message waits for an earlier one or for room in the output,
        ///   before any of it is written
        public func send(_ message: Data) async throws {
            guard isConnected else {
                throw MCPError.transportError(Errno(rawValue: ENOTCONN))
            }
            activeSends += 1
            defer {
                activeSends -= 1
                if activeSends == 0 {
                    sendsDrained?.resume()
                    sendsDrained = nil
                }
            }
            try await acquireOutput()
            defer { releaseOutput() }

            // Add newline as delimiter
            var messageWithNewline = message
            messageWithNewline.append(UInt8(ascii: "\n"))

            var remaining = messageWithNewline
            while !remaining.isEmpty {
                guard isConnected else {
                    throw MCPError.transportError(Errno(rawValue: ENOTCONN))
                }
                do {
                    let written = try remaining.withUnsafeBytes { buffer in
                        try output.write(UnsafeRawBufferPointer(buffer))
                    }
                    if written > 0 {
                        remaining = remaining.dropFirst(written)
                    }
                } catch let error where MCPError.isResourceTemporarilyUnavailable(error) {
                    if remaining.count == messageWithNewline.count {
                        // Nothing is written yet, so a cancelled send passes the output on.
                        try await Task.sleep(for: .milliseconds(10))
                    } else {
                        // Part of the line is out: finish it even if cancelled, or the next
                        // send's message would continue that line.
                        await Self.sleepIgnoringCancellation(for: .milliseconds(10))
                    }
                    continue
                } catch {
                    throw MCPError.transportError(error)
                }
            }
        }

        /// Sleeps for `duration` even if the current task is cancelled.
        private static func sleepIgnoringCancellation(for duration: Duration) async {
            // An unstructured task isn't cancelled with the task that awaits it, and nothing
            // else cancels it, so it always sleeps the full duration.
            _ = await Task { try await Task.sleep(for: duration) }.result
        }

        /// Waits until no other send holds the output, then takes it.
        ///
        /// - Throws: `CancellationError` if the task is cancelled while it waits.
        private func acquireOutput() async throws {
            guard isSending else {
                isSending = true
                return
            }
            let id = nextSendWaiterID
            nextSendWaiterID += 1
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    sendWaiters.append((id: id, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelSendWaiter(id) }
            }
            // Handed the output before `cancelSendWaiter` ran: pass it on unwritten.
            if Task.isCancelled {
                releaseOutput()
                throw CancellationError()
            }
        }

        /// Hands the output to the oldest waiting send, or frees it.
        private func releaseOutput() {
            if sendWaiters.isEmpty {
                isSending = false
            } else {
                sendWaiters.removeFirst().continuation.resume()
            }
        }

        private func cancelSendWaiter(_ id: UInt64) {
            // Not found: the send was already handed the output, and passes it on unwritten.
            guard let index = sendWaiters.firstIndex(where: { $0.id == id }) else { return }
            sendWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }

        /// Receives messages from the transport.
        ///
        /// Messages may be individual JSON-RPC requests, notifications, responses,
        /// or batches containing multiple requests/notifications encoded as JSON arrays.
        /// Each message is guaranteed to be a complete JSON object or array.
        ///
        /// - Returns: An AsyncThrowingStream of Data objects representing JSON-RPC messages
        public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
            return messageStream
        }
    }
#endif
