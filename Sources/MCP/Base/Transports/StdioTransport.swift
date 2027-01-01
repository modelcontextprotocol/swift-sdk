import Logging

import Dispatch
import struct Foundation.Data
import Synchronization

#if canImport(System)
    import System
#else
    // swift-system does not declare `Sendable` for `FileDescriptor` through 1.9.0
    // (apple/swift-system#112), and the package manifest allows `from: "1.0.0"`.
    @preconcurrency import SystemPackage
#endif

// Import for specific low-level operations not yet in Swift System
#if canImport(Darwin)
    import Darwin.POSIX
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(WinSDK)
    import WinSDK
    import ucrt
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    /// An implementation of the MCP stdio transport protocol.
    ///
    /// This transport implements the [stdio transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#stdio)
    /// specification from the Model Context Protocol.
    ///
    /// The stdio transport works by:
    /// - Reading JSON-RPC messages from standard input
    /// - Writing JSON-RPC messages to standard output
    /// - Using newline characters as message delimiters
    ///
    /// The transport never changes the descriptors' status flags (such as `O_NONBLOCK`): it
    /// works with blocking and non-blocking descriptors alike. It suppresses `SIGPIPE` on
    /// writes so sending after the peer closes its read end throws
    /// ``MCPError/transportError(_:)`` with `EPIPE` instead of terminating the process. On
    /// Apple platforms, ``connect()`` enables `F_SETNOSIGPIPE` on a pipe, socket, or terminal
    /// `output`'s open file description (for a socket, the socket itself), which is shared
    /// with duplicated and inherited descriptors, and leaves it enabled on ``disconnect()``;
    /// if `F_SETNOSIGPIPE` fails on a socket (for example when the peer closed before
    /// ``connect()``), writes fall back to `send` / `sendmsg` with `MSG_NOSIGNAL`. On Linux,
    /// each synchronous write burst to a pipe, socket, or terminal masks `SIGPIPE` on the
    /// calling thread, drains a `SIGPIPE` raised by `EPIPE` or a partial pipe write
    /// (preserving any `SIGPIPE` already pending), and restores the thread's signal mask
    /// without changing process-wide signal handlers. On a pipe, a socket or a terminal it
    /// waits until the descriptor is ready before each read and write; the wait blocks no
    /// Swift concurrency thread (on Linux, a single shared background thread watches
    /// descriptors with `poll(2)`), and ``disconnect()`` ends a read or a send that is
    /// waiting. A regular file, or
    /// a device such as `/dev/null`, is read and written directly. The read or write itself
    /// runs on the transport's actor, so on a blocking descriptor that another process reads
    /// or writes too, or on a terminal that reports room for less than `PIPE_BUF` bytes, one
    /// call can block, and the transport waits for it.
    ///
    /// This transport is the recommended option for most MCP applications due to its
    /// simplicity and broad platform support.
    ///
    /// A received message longer than `maximumMessageLength` (16 MiB by default) ends
    /// the receive stream with `internalError`,
    /// so a finite limit bounds the read buffer even when a peer never ends its line.
    /// Pass `maximumMessageLength` to raise the limit, or `Int.max` for no limit.
    ///
    /// The end of the input finishes the receive stream normally. A read that fails, for
    /// example with `EIO`, finishes it by throwing ``MCPError/transportError(_:)`` with the
    /// error, so a ``Client`` fails its pending requests with that error instead of
    /// ``MCPError/connectionClosed``, and ``Server/waitUntilFinished()`` throws it.
    ///
    /// - Important: This transport is available on Apple platforms, Linux distributions with
    ///   glibc (Ubuntu, Debian, Fedora, CentOS, RHEL), the static Linux SDK (musl), and
    ///   Windows.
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
        let maximumMessageLength: Int
        private let input: FileDescriptor
        private let output: FileDescriptor
        /// Logger instance for transport-related events
        public nonisolated let logger: Logger

        private var isConnected = false
        /// Whether ``disconnect()`` ran: the transport cannot connect again.
        private var isClosed = false
        #if canImport(Darwin)
            /// Whether writes to `output` fall back to `send`/`sendmsg` with `MSG_NOSIGNAL`
            /// because `F_SETNOSIGPIPE` failed on a socket descriptor in ``connect()``.
            private(set) var usesSendNoSignal = false
        #endif
        private var readTask: Task<Void, Never>?
        private var disconnectTask: Task<Void, Never>?
        /// The queue used for Darwin dispatch source handlers and unwatched retry timers
        /// (Linux watched descriptors use ``PollReadinessMonitor``).
        private let queue = DispatchQueue(label: "mcp.transport.stdio")
        /// Waits until `input` can be read; set by ``connect()``.
        private var readable: DescriptorReadiness?
        /// Waits until `output` can be written; set by ``connect()``.
        private var writable: DescriptorReadiness?
        /// The sends in progress, including those waiting for their turn. Tests wait on it.
        private(set) var activeSends = 0
        private var sendsDrained: CheckedContinuation<Void, Never>?
        /// Whether a send holds the output. A send can suspend mid-frame waiting for room,
        /// so the others wait in `sendWaiters`, oldest first, and are handed the output in turn.
        private var isSending = false
        private var sendWaiters: [(id: UInt64, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        private var nextSendWaiterID: UInt64 = 0
        private let messageStream: AsyncThrowingStream<Data, Swift.Error>
        private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
        /// The bytes the read buffer's storage spans after the last read was parsed: the
        /// unparsed remainder, plus any consumed prefix still held. Tests check it stays bounded.
        private(set) var receiveBufferSpan = 0
        /// The bytes the read loop has searched for a newline. Tests check that a message read
        /// in many pieces is searched once, not again with each read.
        private(set) var searchedByteCount = 0
        /// The `read` calls the read loop has made, those that failed included. Tests check that
        /// an idle transport makes none.
        private(set) var readCount = 0
        /// The bytes the read loop has read. Tests use it to end a write where a read ends.
        private(set) var receivedByteCount = 0
        /// The times sends have waited for room in the output. Tests check that a send to an
        /// output with room doesn't wait.
        private(set) var sendWaitCount = 0

        /// The most bytes a received message may hold: the limit of one SSE line in
        /// `HTTPClientTransport`. A longer message ends the receive stream.
        static let maxMessageLength = ServerSentEventParser.maxLineLength

        /// The error of a received message longer than `maxMessageLength`.
        static let messageTooLong = "Message longer than 16 MiB"

        static func messageTooLong(limit: Int) -> String {
            limit == maxMessageLength ? messageTooLong : "Message longer than \(limit) bytes"
        }

        /// The most bytes one `write` to a blocking descriptor sends. A pipe reported writable
        /// has room for `PIPE_BUF` bytes (POSIX `write`; kqueue and epoll report a pipe writable
        /// at that mark), and a socket reported writable has at least its send low-water mark
        /// free (`SO_SNDLOWAT`, 2048 bytes on Darwin, where `PIPE_BUF` is 512; Linux reports a
        /// Unix socket writable once three quarters of its send buffer are free, far more than
        /// its `PIPE_BUF` of 4096), so such a write returns without blocking. A terminal can
        /// report room for less, and then the write blocks until the terminal takes the rest.
        static let blockingWriteLength = Int(PIPE_BUF)

        /// The bytes a read loop or a send moves without waiting before it lets other work on
        /// the actor run, such as ``disconnect()`` or the other direction.
        static let bytesBetweenYields = 64 * 1024

        /// Creates a new stdio transport with the specified file descriptors.
        ///
        /// - Parameters:
        ///   - input: File descriptor for reading (defaults to standard input).
        ///   - output: File descriptor for writing (defaults to standard output).
        ///   - maximumMessageLength: The most bytes a received message may hold; a longer one
        ///     ends the receive stream with `internalError`. Defaults to 16 MiB. Pass `Int.max`
        ///     for no limit. Must be positive. About 12 MiB of binary content reaches 16 MiB
        ///     on the wire after base64 encoding.
        ///   - logger: Optional logger instance for transport events.
        public init(
            input: FileDescriptor = FileDescriptor.standardInput,
            output: FileDescriptor = FileDescriptor.standardOutput,
            maximumMessageLength: Int = 16 << 20,
            logger: Logger? = nil
        ) {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            self.maximumMessageLength = maximumMessageLength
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

        /// Establishes connection with the transport.
        ///
        /// This method checks both file descriptors and starts the background message
        /// reading loop. It leaves the descriptors' status flags unchanged and, on Apple
        /// platforms, enables `F_SETNOSIGPIPE` on a pipe, socket, or terminal `output`
        /// (falling back to `send` / `sendmsg` with `MSG_NOSIGNAL` if `F_SETNOSIGPIPE` fails
        /// on a socket) so writes throw `EPIPE` instead of raising `SIGPIPE`.
        ///
        /// - Throws: ``MCPError/transportError(_:)`` when a descriptor is not open or, on
        ///   Linux, when the shared poll monitor cannot be initialized,
        ///   ``MCPError/alreadyConnected`` when the transport is already connected, and
        ///   ``MCPError/connectionClosed`` after ``disconnect()``.
        public func connect() async throws {
            guard !isConnected else {
                throw MCPError.alreadyConnected
            }
            guard !isClosed else {
                throw MCPError.connectionClosed
            }

            let readable = try DescriptorReadiness(input, for: .read, queue: queue)
            let writable: DescriptorReadiness
            do {
                writable = try DescriptorReadiness(output, for: .write, queue: queue)
            } catch {
                await readable.close()
                throw error
            }
            self.readable = readable
            self.writable = writable

            #if canImport(Darwin)
                // Disable SIGPIPE on output's open file description (or socket) without
                // altering process-wide signal handlers or F_GETFL status flags. Left enabled
                // across disconnect() so overlapping, duplicated, or inherited descriptors
                // sharing the open file description cannot have SIGPIPE re-enabled mid-write.
                // When F_SETNOSIGPIPE fails on a socket (for example EINVAL on a pre-closed
                // AF_UNIX socketpair or reset TCP socket), fall back to send/sendmsg with
                // MSG_NOSIGNAL so the kernel reports the real errno without raising SIGPIPE.
                if writable.waitsForReadiness, fcntl(output.rawValue, F_SETNOSIGPIPE, 1) == -1 {
                    let error = Errno(rawValue: errno)
                    if writable.isSocket {
                        usesSendNoSignal = true
                        logger.debug(
                            "F_SETNOSIGPIPE failed on socket output; falling back to MSG_NOSIGNAL",
                            metadata: ["error": "\(LogRedaction.error(error))"])
                    } else {
                        logger.warning(
                            "Failed to enable F_SETNOSIGPIPE on output descriptor",
                            metadata: ["error": "\(LogRedaction.error(error))"])
                    }
                }
            #endif

            isConnected = true
            logger.debug("Transport connected successfully")

            // Start reading loop in background
            readTask = Task {
                await readLoop(readable)
            }
        }

        /// Whether `error` is `EAGAIN`: a read or write on a descriptor that the caller made
        /// non-blocking found no data, or no room.
        private static func wouldBlock(_ error: any Swift.Error) -> Bool {
            (error as? Errno) == .resourceTemporarilyUnavailable
        }

        /// Continuous loop that reads and processes incoming messages
        ///
        /// This method runs in the background while the transport is connected,
        /// parsing complete messages delimited by newlines and yielding them
        /// to the message stream. Before each read it waits until the input is
        /// readable. A message longer than `maximumMessageLength` ends the stream
        /// with `internalError`, and a failed read with `transportError`.
        private func readLoop(_ readable: DescriptorReadiness) async {
            let bufferSize = 65536
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            var pendingData = Data()
            // The bytes at the start of `pendingData` already searched for a newline, so each
            // read searches only the bytes it added.
            var searched = 0
            var failure: MCPError?
            // Whether the last read found no data: the next one waits for the source, whatever
            // `poll` says.
            var mustWait = false
            var bytesSinceYield = 0

            while isConnected && !Task.isCancelled {
                do {
                    // Reading without waiting keeps the actor until the input runs dry; give
                    // sends and disconnect() a turn now and then.
                    if bytesSinceYield >= Self.bytesBetweenYields {
                        bytesSinceYield = 0
                        await Task.yield()
                        continue
                    }
                    // A readable descriptor returns at least one byte, or 0 at the end of the
                    // input, without blocking, whatever its flags. Waiting hops off the actor,
                    // so only wait when the input isn't readable now.
                    if mustWait || !readable.isReadyNow() {
                        try await readable.wait(cancellable: true, afterWouldBlock: mustWait)
                        bytesSinceYield = 0
                        guard isConnected else { break }
                    }
                    mustWait = false
                    readCount &+= 1
                    let bytesRead = try buffer.withUnsafeMutableBufferPointer { pointer in
                        try input.read(into: UnsafeMutableRawBufferPointer(pointer))
                    }

                    if bytesRead == 0 {
                        logger.notice("EOF received")
                        break
                    }
                    receivedByteCount &+= bytesRead
                    bytesSinceYield += bytesRead

                    pendingData.append(contentsOf: buffer[..<bytesRead])

                    // Process complete messages
                    var tooLong = false
                    while true {
                        let unsearched = pendingData[(pendingData.startIndex + searched)...]
                        guard let newlineIndex = unsearched.firstByteIndex(of: UInt8(ascii: "\n")) else {
                            searchedByteCount &+= unsearched.count
                            searched = pendingData.count
                            break
                        }
                        searchedByteCount &+= newlineIndex + 1 - unsearched.startIndex
                        let messageLength = newlineIndex - pendingData.startIndex

                        guard messageLength <= maximumMessageLength else {
                            pendingData = pendingData[(newlineIndex + 1)...]
                            searched = 0
                            tooLong = true
                            break
                        }

                        let message: Data
                        if newlineIndex + 1 == pendingData.endIndex {
                            if pendingData.startIndex == 0 {
                                // Common case: trim trailing '\n' in place and hand off without copying.
                                pendingData.removeLast()
                                message = pendingData
                            } else {
                                message = Data(pendingData[..<newlineIndex])
                            }
                            // Reset to a fresh empty `Data` so `startIndex` returns to 0 and releases
                            // any backing storage retained by a trailing slice.
                            pendingData = Data()
                        } else {
                            message = Data(pendingData[..<newlineIndex])
                            pendingData = pendingData[(newlineIndex + 1)...]
                        }
                        searched = 0

                        if !message.isEmpty {
                            logger.trace(
                                "Message received", metadata: ["size": "\(message.count)"])
                            messageContinuation.yield(message)
                        }
                    }
                    // A message over the limit, or the start of one, ends the stream instead of
                    // growing the buffer without bound.
                    if tooLong || pendingData.count > maximumMessageLength {
                        logger.error(
                            "Received a message longer than the limit",
                            metadata: ["limit": "\(maximumMessageLength)"])
                        failure = .internalError(Self.messageTooLong(limit: maximumMessageLength))
                        break
                    }
                    // Slicing only moves startIndex, and the next append grows the same
                    // storage, so drop the consumed prefix.
                    if pendingData.startIndex != 0 {
                        pendingData = pendingData.isEmpty ? Data() : Data(pendingData)
                    }
                    receiveBufferSpan = pendingData.endIndex
                } catch let error where Self.wouldBlock(error) {
                    // Another reader of a non-blocking input took the data first.
                    mustWait = true
                    continue
                } catch {
                    // `disconnect()` cancels the loop and closes `readable`: the stream
                    // finishes normally. Any other error is a failed read, such as `EIO`, or
                    // `ECONNRESET` on a socket, which the stream ends with, so the client or
                    // server sees a failure rather than the end of the input.
                    if !Task.isCancelled && isConnected {
                        logger.error("Read error occurred", metadata: ["error": "\(LogRedaction.error(error))"])
                        failure = .transportError(error)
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

        /// Disconnects from the transport.
        ///
        /// This stops the message reading loop, ends the sends in progress, releases
        /// associated resources and finishes the stream ``receive()`` returns. It leaves
        /// the descriptors open, with their status flags unchanged; on Apple platforms,
        /// `F_SETNOSIGPIPE` enabled by ``connect()`` remains enabled. Calling it again,
        /// or before ``connect()``, leaves the transport closed.
        public func disconnect() async {
            if let disconnectTask {
                await disconnectTask.value
                return
            }
            guard !isClosed else { return }
            isClosed = true
            guard isConnected else {
                messageContinuation.finish()
                return
            }
            isConnected = false
            let read = readTask
            read?.cancel()
            let readable = readable
            let writable = writable
            let cleanup = Task {
                // Wakes a read waiting for input and a send waiting for room, and returns once
                // neither source watches its descriptor, so the caller may close it.
                await readable?.close()
                await writable?.close()
                await read?.value
                if activeSends > 0 {
                    await withCheckedContinuation { continuation in
                        sendsDrained = continuation
                    }
                }
                readTask = nil
                self.readable = nil
                self.writable = nil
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
        /// The end of the input doesn't close the output, and neither does a failed read: a
        /// peer that closes its end of the input pipe can still read what is sent, until
        /// ``disconnect()``.
        ///
        /// - Parameters:
        ///   - message: The message data to send (without a trailing newline)
        ///   - options: Ignored: stdio has no streams per request and no headers.
        /// - Throws: ``MCPError/connectionClosed`` after ``disconnect()``,
        ///   ``MCPError/notConnected`` before ``connect()``,
        ///   `CancellationError` if the task is cancelled before any of the message is written
        ///   (while waiting for an earlier send, while waiting for room in the output, or when
        ///   a message larger than one atomic write cannot be guaranteed to finish without
        ///   waiting), or the error of the write.
        public func send(_ message: Data, options: TransportSendOptions) async throws {
            guard !isClosed else {
                throw MCPError.connectionClosed
            }
            guard isConnected, let writable else {
                throw MCPError.notConnected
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

            // A message that fits within one atomic write (`PIPE_BUF`) can still complete
            // without waiting when a cancelled task sends into an output with room (for
            // example a cancellation notification). A larger message on a readiness-watched
            // descriptor could write a partial frame and then trap itself in an uncancellable
            // wait, and a non-ready output would have to wait regardless of size, so reject
            // both before writing anything.
            let messageCount = message.count
            if Task.isCancelled && writable.waitsForReadiness
                && (messageCount + 1 > Self.blockingWriteLength || !writable.isReadyNow())
            {
                throw CancellationError()
            }

            // A write to a blocking pipe, socket or terminal waits for room first, and writes
            // what that room holds. A non-blocking descriptor is written at once and fails with
            // `EAGAIN` when full; a regular file or a device such as /dev/null is always ready.
            // Waiting hops off the actor, so it waits only when the output has no room now.
            // Write `message` and the trailing `\n` without copying `message`.
            var wouldBlock = false
            var bytesSinceYield = 0
            // Read once before the loop and refresh after a readiness wait, EAGAIN, or yield
            // so a blocking pipe does not invoke fcntl(F_GETFL) on every PIPE_BUF chunk.
            var isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
            var messageOffset = 0
            var newlineWritten = false
            while !newlineWritten {
                // Writing without waiting keeps the actor until the output fills; give the
                // read loop and disconnect() a turn now and then.
                if bytesSinceYield >= Self.bytesBetweenYields {
                    bytesSinceYield = 0
                    await Task.yield()
                    isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
                }
                guard isConnected else {
                    throw MCPError.connectionClosed
                }
                // Nothing is written yet, so a cancelled send passes the output on. Once part
                // of the line is out, finish it even if cancelled, or the next send's message
                // would continue that line.
                let nothingWritten = messageOffset == 0
                if wouldBlock || (isBlocking && !writable.isReadyNow()) {
                    // After EAGAIN, checks cancellation and awaits the source; otherwise
                    // returns at once when the output has room.
                    sendWaitCount &+= 1
                    try await writable.wait(cancellable: nothingWritten, afterWouldBlock: wouldBlock)
                    bytesSinceYield = 0
                    guard isConnected else {
                        throw MCPError.connectionClosed
                    }
                    isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
                }
                #if canImport(Darwin)
                    let useSendNoSignal = usesSendNoSignal
                #else
                    let useSendNoSignal = false
                #endif
                do {
                    // Batch synchronous chunks up to `bytesBetweenYields` under a single
                    // thread-local SIGPIPE mask on Linux (no-op on Darwin or unwatched fds).
                    try Self.suppressingSIGPIPE(if: writable.waitsForReadiness) { sawShortWrite in
                        while !newlineWritten && bytesSinceYield < Self.bytesBetweenYields {
                            let remainingMessage = messageCount - messageOffset
                            let requested: Int
                            let written: Int
                            if remainingMessage == 0 {
                                requested = 1
                                var newline: UInt8 = UInt8(ascii: "\n")
                                written = try withUnsafeBytes(of: &newline) { buffer in
                                    try Self.writeBytes(
                                        buffer, to: output, useSendNoSignal: useSendNoSignal)
                                }
                                if written > 0 {
                                    newlineWritten = true
                                }
                            } else if !isBlocking || remainingMessage + 1 <= Self.blockingWriteLength {
                                requested = remainingMessage + 1
                                written = try Self.writeWithNewline(
                                    to: output, message: message, offset: messageOffset,
                                    useSendNoSignal: useSendNoSignal)
                                if written > remainingMessage {
                                    messageOffset = messageCount
                                    newlineWritten = true
                                } else {
                                    messageOffset += written
                                }
                            } else {
                                requested = Self.blockingWriteLength
                                let start = message.startIndex + messageOffset
                                let end = start + Self.blockingWriteLength
                                written = try message[start..<end].withUnsafeBytes { buffer in
                                    try Self.writeBytes(
                                        buffer, to: output, useSendNoSignal: useSendNoSignal)
                                }
                                messageOffset += written
                            }
                            if written < requested {
                                sawShortWrite = true
                            }
                            if written == 0 {
                                wouldBlock = true
                                isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
                                break
                            }
                            bytesSinceYield += written
                            wouldBlock = false
                            if !newlineWritten && bytesSinceYield < Self.bytesBetweenYields
                                && isBlocking && !writable.isReadyNow()
                            {
                                break
                            }
                        }
                    }
                } catch let error where Self.wouldBlock(error) {
                    wouldBlock = true
                    isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
                } catch {
                    throw MCPError.transportError(error)
                }
            }
        }

        /// Writes `buffer` to `descriptor`, using `send(..., MSG_NOSIGNAL)` on Darwin when
        /// `useSendNoSignal` is enabled for a socket where `F_SETNOSIGPIPE` failed.
        private static func writeBytes(
            _ buffer: UnsafeRawBufferPointer,
            to descriptor: FileDescriptor,
            useSendNoSignal: Bool
        ) throws -> Int {
            #if canImport(Darwin)
                if useSendNoSignal {
                    guard let base = buffer.baseAddress, !buffer.isEmpty else { return 0 }
                    while true {
                        let written = Darwin.send(
                            descriptor.rawValue, base, buffer.count, MSG_NOSIGNAL)
                        if written >= 0 {
                            return written
                        }
                        let err = Errno(rawValue: errno)
                        if err == .interrupted {
                            continue
                        }
                        throw err
                    }
                }
            #endif
            return try descriptor.write(buffer)
        }

        /// Writes `message[offset...]` followed by `\n` in a single scatter-gather `writev`
        /// (or `sendmsg` with `MSG_NOSIGNAL` on Darwin sockets where `F_SETNOSIGPIPE` failed),
        /// avoiding copying `message`. Retries on `EINTR` like `FileDescriptor.write`.
        private static func writeWithNewline(
            to descriptor: FileDescriptor,
            message: Data,
            offset: Int,
            useSendNoSignal: Bool = false
        ) throws -> Int {
            var newline: UInt8 = UInt8(ascii: "\n")
            return try message.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return 0 }
                let count = rawBuffer.count - offset
                let sliceBase = base.advanced(by: offset)
                return try withUnsafeMutablePointer(to: &newline) { newlinePtr in
                    var iovecs = (
                        iovec(iov_base: UnsafeMutableRawPointer(mutating: sliceBase), iov_len: count),
                        iovec(iov_base: UnsafeMutableRawPointer(newlinePtr), iov_len: 1)
                    )
                    return try withUnsafeMutablePointer(to: &iovecs) { iovPtr in
                        try iovPtr.withMemoryRebound(to: iovec.self, capacity: 2) { ptr in
                            while true {
                                let written: Int
                                #if canImport(Darwin)
                                    if useSendNoSignal {
                                        var header = msghdr()
                                        header.msg_iov = ptr
                                        header.msg_iovlen = 2
                                        written = Darwin.sendmsg(
                                            descriptor.rawValue, &header, MSG_NOSIGNAL)
                                    } else {
                                        written = writev(descriptor.rawValue, ptr, 2)
                                    }
                                #else
                                    written = writev(descriptor.rawValue, ptr, 2)
                                #endif
                                if written >= 0 {
                                    return written
                                }
                                let err = Errno(rawValue: errno)
                                if err == .interrupted {
                                    continue
                                }
                                throw err
                            }
                        }
                    }
                }
            }
        }

        /// Executes synchronous writes while ensuring `SIGPIPE` does not terminate the process.
        ///
        /// On Darwin, `F_SETNOSIGPIPE` (or `MSG_NOSIGNAL` fallback for sockets) suppresses
        /// `SIGPIPE`, so writes run directly. On Linux (glibc and musl), when `enabled` is
        /// `true` (pipes, sockets, and terminals), `SIGPIPE` is blocked on the calling thread
        /// for the duration of `body`, any thread-pending `SIGPIPE` generated by an `EPIPE`
        /// failure or a partial pipe write (signaled via `sawShortWrite`) is drained with
        /// `sigtimedwait`, and the thread's previous signal mask is restored before returning.
        /// Because `sigtimedwait` dequeues from either the thread-pending or process-pending
        /// set, a concurrent process-directed `SIGPIPE` arriving in the same drain window can
        /// share that dequeue, which is benign for `SIGPIPE`.
        static func suppressingSIGPIPE<T>(
            if enabled: Bool = true,
            _ body: (_ sawShortWrite: inout Bool) throws -> T
        ) throws -> T {
            #if canImport(Darwin)
                var sawShortWrite = false
                return try body(&sawShortWrite)
            #else
                guard enabled else {
                    var sawShortWrite = false
                    return try body(&sawShortWrite)
                }
                var pipeSet = sigset_t()
                _ = sigemptyset(&pipeSet)
                _ = sigaddset(&pipeSet, SIGPIPE)
                var oldSet = sigset_t()
                let masked = pthread_sigmask(SIG_BLOCK, &pipeSet, &oldSet) == 0
                let wasBlocked = masked && sigismember(&oldSet, SIGPIPE) == 1
                var wasPending = false
                if wasBlocked {
                    var pending = sigset_t()
                    if sigpending(&pending) == 0 {
                        wasPending = sigismember(&pending, SIGPIPE) == 1
                    }
                }
                var shouldDrain = false
                defer {
                    if shouldDrain && masked && !wasPending {
                        var timeout = timespec()
                        while sigtimedwait(&pipeSet, nil, &timeout) < 0 && errno == EINTR {}
                    }
                    if masked && !wasBlocked {
                        _ = pthread_sigmask(SIG_SETMASK, &oldSet, nil)
                    }
                }
                do {
                    return try body(&shouldDrain)
                } catch let error as Errno where error == .brokenPipe {
                    shouldDrain = true
                    throw error
                }
            #endif
        }

        /// Whether `descriptor` is in non-blocking mode. Reads its flags without changing them.
        private static func isNonBlocking(_ descriptor: FileDescriptor) -> Bool {
            let flags = fcntl(descriptor.rawValue, F_GETFL)
            return flags >= 0 && flags & O_NONBLOCK != 0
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
            nextSendWaiterID &+= 1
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
        /// Every call returns the same stream; iterate it from one task only. It finishes at
        /// the end of the input and at ``disconnect()``. A read that fails, such as with `EIO`,
        /// or with `ECONNRESET` on a socket, finishes it by throwing
        /// ``MCPError/transportError(_:)`` with the error. After the end of the input or a
        /// failed read, sends still work until ``disconnect()``: the output is a descriptor of
        /// its own.
        ///
        /// - Returns: An AsyncThrowingStream of Data objects representing JSON-RPC messages
        public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
            return messageStream
        }
    }

    // MARK: - PollReadinessMonitor

    /// Shared background `poll(2)` loop used by ``DescriptorReadiness`` on Linux.
    ///
    /// On Linux, `swift-corelibs-libdispatch` (`event_epoll.c`) dispatches `EPOLLIN`,
    /// `EPOLLOUT`, and `EPOLLHUP` for descriptor sources but ignores `EPOLLERR`, which
    /// Linux's `pipe_poll` reports without `EPOLLOUT` or `EPOLLHUP` when the read end of a
    /// full pipe closes. Watching descriptors with `poll(2)` wakes immediately on `POLLERR`
    /// as well as `POLLIN`, `POLLOUT`, `POLLHUP`, and `POLLNVAL`, and keeps idle transports
    /// unpolled until a caller actually waits.
    final class PollReadinessMonitor: Sendable {
        private struct Registration: Sendable {
            let fd: Int32
            let events: Int16
            let onReady: @Sendable () -> Void
        }

        private struct State: Sendable {
            var nextID: UInt64 = 1
            var registrations: [UInt64: Registration] = [:]
            var inFlightIDs: Set<UInt64> = []
            var releaseWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
        }

        private final class ThreadBox: Sendable {
            let body: @Sendable () -> Void
            init(_ body: @escaping @Sendable () -> Void) { self.body = body }
        }

        private static let sharedInstance = Mutex<PollReadinessMonitor?>(nil)

        static func shared() throws -> PollReadinessMonitor {
            do {
                return try sharedInstance.withLock { instance in
                    if let instance {
                        return instance
                    }
                    let created = try PollReadinessMonitor()
                    instance = created
                    return created
                }
            } catch {
                throw MCPError.transportError(error)
            }
        }

        private let wakeReadFD: Int32
        private let wakeWriteFD: Int32
        private let state = Mutex(State())

        private init() throws {
            let (readFD, writeFD) = try Self.makeWakeChannel()
            self.wakeReadFD = readFD
            self.wakeWriteFD = writeFD

            let status = Self.spawnMonitorThread { [self] in
                self.runLoop()
            }
            if status != 0 {
                _ = close(wakeReadFD)
                _ = close(wakeWriteFD)
                throw Errno(rawValue: status)
            }
        }

        private static func makeWakeChannel() throws -> (readFD: Int32, writeFD: Int32) {
            #if canImport(Glibc) || canImport(Musl)
                // Create the wake channel atomically with `SOCK_CLOEXEC | SOCK_NONBLOCK` so a
                // concurrent fork/exec cannot inherit the descriptors, without relying on
                // `pipe2` (not exported by Swift's Glibc/Musl modules) or swift-system 1.7+.
                #if canImport(Glibc)
                    let type =
                        Int32(SOCK_STREAM.rawValue)
                        | Int32(bitPattern: Glibc.SOCK_CLOEXEC.rawValue)
                        | Int32(bitPattern: Glibc.SOCK_NONBLOCK.rawValue)
                #else
                    let type = SOCK_STREAM | Musl.SOCK_CLOEXEC | Musl.SOCK_NONBLOCK
                #endif
                var fds: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, type, 0, &fds) == 0 else {
                    throw Errno(rawValue: errno)
                }
                return (fds[0], fds[1])
            #else
                let (readEnd, writeEnd) = try FileDescriptor.pipe()
                do {
                    try Self.configureWakeDescriptor(readEnd.rawValue)
                    try Self.configureWakeDescriptor(writeEnd.rawValue)
                } catch {
                    try? readEnd.close()
                    try? writeEnd.close()
                    throw error
                }
                return (readEnd.rawValue, writeEnd.rawValue)
            #endif
        }

        #if canImport(Darwin)
            private static func configureWakeDescriptor(_ fd: Int32) throws {
                guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                    throw Errno(rawValue: errno)
                }
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                    throw Errno(rawValue: errno)
                }
            }
        #endif

        private static func spawnMonitorThread(_ body: @escaping @Sendable () -> Void) -> Int32 {
            var attr = pthread_attr_t()
            let initStatus = pthread_attr_init(&attr)
            guard initStatus == 0 else { return initStatus }
            defer { _ = pthread_attr_destroy(&attr) }

            let detachStatus = pthread_attr_setdetachstate(&attr, Int32(PTHREAD_CREATE_DETACHED))
            guard detachStatus == 0 else { return detachStatus }

            let box = Unmanaged.passRetained(ThreadBox(body))
            let opaque = box.toOpaque()
            let status: Int32
            #if canImport(Darwin)
                var thread: pthread_t?
                status = pthread_create(
                    &thread,
                    &attr,
                    { raw in
                        pthread_setname_np("mcp.stdio.readiness")
                        let box = Unmanaged<ThreadBox>.fromOpaque(raw).takeRetainedValue()
                        box.body()
                        return nil
                    },
                    opaque
                )
            #else
                #if canImport(Musl)
                    var thread: OpaquePointer? = nil
                #else
                    var thread = pthread_t()
                #endif
                status = pthread_create(
                    &thread,
                    &attr,
                    { raw in
                        guard let raw else { return nil }
                        let box = Unmanaged<ThreadBox>.fromOpaque(raw).takeRetainedValue()
                        box.body()
                        return nil
                    },
                    opaque
                )
            #endif
            if status != 0 {
                box.release()
            }
            return status
        }

        func allocateID() -> UInt64 {
            state.withLock { state in
                defer { state.nextID &+= 1 }
                return state.nextID
            }
        }

        /// Registers a one-shot readiness notification for `fd`.
        func register(
            id: UInt64,
            fd: Int32,
            events: Int16,
            onReady: @escaping @Sendable () -> Void
        ) {
            state.withLock { state in
                state.registrations[id] = Registration(fd: fd, events: events, onReady: onReady)
            }
            signalWake()
        }

        /// Removes any active registration for `id` and wakes the poll loop if needed.
        func unregister(id: UInt64) {
            let needsWake = state.withLock { state in
                let removed = state.registrations.removeValue(forKey: id) != nil
                let inFlight = state.inFlightIDs.contains(id)
                return removed || inFlight
            }
            if needsWake {
                signalWake()
            }
        }

        /// Whether `id` is currently included in an active `poll(2)` call. Tests wait on it
        /// to synchronize deterministically without fixed sleeps.
        func isPolling(id: UInt64) -> Bool {
            state.withLock { $0.inFlightIDs.contains(id) }
        }

        /// Waits until `id` is no longer being watched by an active `poll(2)` call.
        /// Callers must call ``unregister(id:)`` before calling this method.
        func waitUntilReleased(id: UInt64) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let inFlight = state.withLock { state -> Bool in
                    if state.inFlightIDs.contains(id) {
                        state.releaseWaiters[id, default: []].append(continuation)
                        return true
                    }
                    return false
                }
                if inFlight {
                    signalWake()
                } else {
                    continuation.resume()
                }
            }
        }

        private func signalWake() {
            var byte: UInt8 = 1
            while true {
                let written = write(wakeWriteFD, &byte, 1)
                if written >= 0 { return }
                if Errno(rawValue: errno) == .interrupted { continue }
                return
            }
        }

        private func drainWakePipe() {
            var scratch: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
                (0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &scratch) { raw in
                guard let base = raw.baseAddress else { return }
                while true {
                    let count = read(wakeReadFD, base, raw.count)
                    if count > 0 { continue }
                    if count < 0 && Errno(rawValue: errno) == .interrupted { continue }
                    return
                }
            }
        }

        private func runLoop() {
            var entries: [pollfd] = []
            var polledIDs: [UInt64] = []
            var consecutiveErrors = 0

            while true {
                let released: [CheckedContinuation<Void, Never>] = state.withLock { state in
                    state.inFlightIDs.removeAll(keepingCapacity: true)
                    entries.removeAll(keepingCapacity: true)
                    polledIDs.removeAll(keepingCapacity: true)
                    entries.append(pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0))
                    for (id, registration) in state.registrations {
                        entries.append(
                            pollfd(fd: registration.fd, events: registration.events, revents: 0))
                        polledIDs.append(id)
                        state.inFlightIDs.insert(id)
                    }
                    var drained: [CheckedContinuation<Void, Never>] = []
                    for id in Array(state.releaseWaiters.keys) where !state.inFlightIDs.contains(id) {
                        if let waiters = state.releaseWaiters.removeValue(forKey: id) {
                            drained.append(contentsOf: waiters)
                        }
                    }
                    return drained
                }
                for waiter in released {
                    waiter.resume()
                }

                let result = entries.withUnsafeMutableBufferPointer { buffer in
                    poll(buffer.baseAddress, nfds_t(buffer.count), -1)
                }
                if result < 0 {
                    if Errno(rawValue: errno) == .interrupted {
                        continue
                    }
                    consecutiveErrors += 1
                    if consecutiveErrors >= 5 {
                        consecutiveErrors = 0
                        let callbacks: [@Sendable () -> Void] = state.withLock { state in
                            state.inFlightIDs.removeAll(keepingCapacity: true)
                            let active = Array(state.registrations.values.map(\.onReady))
                            state.registrations.removeAll(keepingCapacity: true)
                            return active
                        }
                        for callback in callbacks {
                            callback()
                        }
                    }
                    var delay = timespec(tv_sec: 0, tv_nsec: 1_000_000)
                    _ = nanosleep(&delay, nil)
                    continue
                }
                consecutiveErrors = 0

                if entries[0].revents != 0 {
                    drainWakePipe()
                }

                var readyIDs: [UInt64] = []
                for index in polledIDs.indices where entries[index + 1].revents != 0 {
                    readyIDs.append(polledIDs[index])
                }

                let (callbacks, postPollReleased) = state.withLock {
                    state -> ([@Sendable () -> Void], [CheckedContinuation<Void, Never>]) in
                    state.inFlightIDs.removeAll(keepingCapacity: true)
                    var callbacks: [@Sendable () -> Void] = []
                    for id in readyIDs {
                        if let registration = state.registrations.removeValue(forKey: id) {
                            callbacks.append(registration.onReady)
                        }
                    }
                    var drained: [CheckedContinuation<Void, Never>] = []
                    for id in Array(state.releaseWaiters.keys) where state.registrations[id] == nil {
                        if let waiters = state.releaseWaiters.removeValue(forKey: id) {
                            drained.append(contentsOf: waiters)
                        }
                    }
                    return (callbacks, drained)
                }
                for callback in callbacks {
                    callback()
                }
                for waiter in postPollReleased {
                    waiter.resume()
                }
            }
        }
    }

    // MARK: - DescriptorReadiness

    /// Waits until a descriptor can be read or written, without changing its flags.
    ///
    /// A pipe, a socket or a terminal is watched while a caller waits (by a dispatch source on
    /// Darwin and by ``PollReadinessMonitor`` on Linux), so an idle descriptor costs no
    /// wake-ups. A `poll` that doesn't wait checks the descriptor before each wait and after
    /// each wake-up. Other descriptors are always ready: POSIX `select` reports a regular file
    /// ready, kqueue never reports one at its end ready, and epoll refuses regular files and
    /// devices such as /dev/null, whose reads and writes don't block.
    // @unchecked Sendable: `backend` holds either a dispatch source (which libdispatch lets any
    // thread resume, suspend, and cancel; this class calls those only while it holds `state`,
    // keeping its suspend count balanced) or a `Sendable` `PollReadinessMonitor`. Every mutable
    // field is in `state`, behind a Mutex.
    final class DescriptorReadiness: @unchecked Sendable {
        /// Whether to wait until the descriptor can be read, or written.
        enum Direction {
            case read
            case write
        }

        private enum Backend {
            case dispatchSource(any DispatchSourceProtocol)
            case poll(PollReadinessMonitor, UInt64)
        }

        private struct Waiter {
            let id: UInt64
            let continuation: CheckedContinuation<Void, any Swift.Error>
            let isCancellable: Bool
        }

        private struct State {
            var waiters: [Waiter] = []
            var nextWaiterID: UInt64 = 0
            /// Monotonic counter invalidating stale one-shot readiness callbacks.
            var armGeneration: UInt64 = 0
            /// Whether the backend is currently armed. For a dispatch source, a new source is
            /// inactive, which `resume()` ends as it ends a suspension.
            var isRunning = false
            var isClosed = false
            /// Whether the dispatch source no longer watches the descriptor: its cancel handler ran.
            var isReleased = false
            var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        }

        private let descriptor: FileDescriptor
        private let direction: Direction
        private let queue: DispatchQueue
        /// The readiness backend, or `nil` for a descriptor that is always ready.
        private let backend: Backend?
        private let state = Mutex(State())

        /// Whether the descriptor is a socket (`S_IFSOCK`).
        let isSocket: Bool
        /// Whether the descriptor is watched for readiness, rather than always ready.
        var waitsForReadiness: Bool { backend != nil }

        /// Whether this readiness waiter is currently inside an active `PollReadinessMonitor`
        /// `poll(2)` call. Tests use it to synchronize without fixed sleeps.
        var isPollingInMonitor: Bool {
            guard case .poll(let monitor, let id) = backend else { return false }
            return monitor.isPolling(id: id)
        }

        private var pollEvents: Int16 {
            Int16(direction == .read ? POLLIN : POLLOUT)
        }

        /// Creates a waiter for `descriptor`, using `queue` for Darwin dispatch source handlers
        /// and unwatched retry timers (Linux watched descriptors use ``PollReadinessMonitor``).
        ///
        /// - Throws: ``MCPError/transportError(_:)`` when the descriptor is not open or the
        ///   Linux poll monitor cannot be initialized.
        convenience init(
            _ descriptor: FileDescriptor,
            for direction: Direction,
            queue: DispatchQueue
        ) throws {
            #if canImport(Darwin)
                try self.init(descriptor, for: direction, queue: queue, usePollMonitor: false, pollMonitor: nil)
            #else
                try self.init(descriptor, for: direction, queue: queue, usePollMonitor: true, pollMonitor: nil)
            #endif
        }

        /// Creates a waiter using `pollMonitor` so tests can exercise the Linux
        /// `PollReadinessMonitor` backend on every platform.
        convenience init(
            _ descriptor: FileDescriptor,
            for direction: Direction,
            queue: DispatchQueue,
            pollMonitor: PollReadinessMonitor
        ) throws {
            try self.init(descriptor, for: direction, queue: queue, usePollMonitor: true, pollMonitor: pollMonitor)
        }

        private init(
            _ descriptor: FileDescriptor,
            for direction: Direction,
            queue: DispatchQueue,
            usePollMonitor: Bool,
            pollMonitor: PollReadinessMonitor?
        ) throws {
            var status = stat()
            guard fstat(descriptor.rawValue, &status) == 0 else {
                throw MCPError.transportError(Errno(rawValue: errno))
            }
            let type = status.st_mode & mode_t(S_IFMT)
            let isSocket = type == mode_t(S_IFSOCK)
            let watched =
                type == mode_t(S_IFIFO) || isSocket || isatty(descriptor.rawValue) == 1
            self.descriptor = descriptor
            self.direction = direction
            self.queue = queue
            self.isSocket = isSocket
            guard watched else {
                self.backend = nil
                state.withLock { $0.isReleased = true }
                return
            }
            if usePollMonitor {
                let monitor = try pollMonitor ?? PollReadinessMonitor.shared()
                self.backend = .poll(monitor, monitor.allocateID())
            } else {
                let source: any DispatchSourceProtocol =
                    switch direction {
                    case .read:
                        DispatchSource.makeReadSource(fileDescriptor: descriptor.rawValue, queue: queue)
                    case .write:
                        DispatchSource.makeWriteSource(fileDescriptor: descriptor.rawValue, queue: queue)
                    }
                self.backend = .dispatchSource(source)
                source.setEventHandler { [weak self] in self?.descriptorIsReady() }
                source.setCancelHandler { [weak self] in self?.sourceIsReleased() }
            }
        }

        deinit {
            // `close()` normally ran. A dispatch source must not be released while inactive or
            // suspended, so end both; a poll registration must be removed.
            state.withLock { state in
                guard !state.isClosed else { return }
                state.isClosed = true
                state.armGeneration &+= 1
                switch backend {
                case .dispatchSource(let source):
                    source.cancel()
                    if !state.isRunning {
                        state.isRunning = true
                        source.resume()
                    }
                case .poll(let monitor, let id):
                    monitor.unregister(id: id)
                case nil:
                    break
                }
            }
        }

        /// Returns once the descriptor is ready: at once when it is ready now, even if the task
        /// is cancelled.
        ///
        /// A wake-up the descriptor no longer backs, such as an event the source delivers once
        /// resumed for data read since, is checked and waited out, so a read or write on a
        /// blocking descriptor that follows doesn't block.
        ///
        /// - Parameters:
        ///   - cancellable: Whether cancelling the task ends the wait.
        ///   - afterWouldBlock: Whether the preceding non-blocking I/O call returned `EAGAIN`:
        ///     checks cancellation and awaits the source before re-checking `poll`.
        /// - Throws: ``MCPError/connectionClosed`` after ``close()``; `CancellationError` when
        ///   `cancellable` and the task is cancelled while the descriptor isn't ready.
        func wait(cancellable: Bool, afterWouldBlock: Bool = false) async throws {
            guard backend != nil else {
                try state.withLock { state in
                    if state.isClosed { throw MCPError.connectionClosed }
                }
                if afterWouldBlock {
                    // An unwatched non-blocking descriptor returning EAGAIN has no readiness
                    // source to wake us; pace retries briefly instead of spinning at 100% CPU.
                    if cancellable {
                        try await Task.sleep(for: .milliseconds(1))
                    } else {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            queue.asyncAfter(deadline: .now() + .milliseconds(1)) {
                                continuation.resume()
                            }
                        }
                    }
                    try state.withLock { state in
                        if state.isClosed { throw MCPError.connectionClosed }
                    }
                    return
                }
                // Lets the actor that waits run other work between reads of a long file.
                await Task.yield()
                return
            }
            var woke = false
            var skipInitialPoll = afterWouldBlock
            while true {
                try state.withLock { state in
                    if state.isClosed { throw MCPError.connectionClosed }
                }
                if !skipInitialPoll {
                    switch readinessNow() {
                    case true?: return
                    // `poll` can't tell: trust the source once it fired.
                    case nil where woke: return
                    default: break
                    }
                }
                skipInitialPoll = false
                try await nextEvent(cancellable: cancellable)
                woke = true
            }
        }

        /// Returns at the backend's next readiness event.
        private func nextEvent(cancellable: Bool) async throws {
            let id = state.withLock { state in
                defer { state.nextWaiterID &+= 1 }
                return state.nextWaiterID
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Swift.Error>) in
                    let failure: (any Swift.Error)? = state.withLock { state in
                        if state.isClosed { return MCPError.connectionClosed }
                        if cancellable && Task.isCancelled { return CancellationError() }
                        state.waiters.append(
                            Waiter(id: id, continuation: continuation, isCancellable: cancellable))
                        if !state.isRunning {
                            state.isRunning = true
                            state.armGeneration &+= 1
                            let generation = state.armGeneration
                            switch backend {
                            case .dispatchSource(let source):
                                source.resume()
                            case .poll(let monitor, let registrationID):
                                monitor.register(
                                    id: registrationID,
                                    fd: descriptor.rawValue,
                                    events: pollEvents
                                ) { [weak self] in
                                    self?.descriptorIsReady(generation: generation)
                                }
                            case nil:
                                break
                            }
                        }
                        return nil
                    }
                    if let failure { continuation.resume(throwing: failure) }
                }
            } onCancel: {
                guard cancellable else { return }
                let waiter = state.withLock { state -> Waiter? in
                    guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    let waiter = state.waiters.remove(at: index)
                    if state.waiters.isEmpty && state.isRunning && !state.isClosed {
                        state.isRunning = false
                        state.armGeneration &+= 1
                        switch backend {
                        case .dispatchSource(let source):
                            source.suspend()
                        case .poll(let monitor, let registrationID):
                            monitor.unregister(id: registrationID)
                        case nil:
                            break
                        }
                    }
                    return waiter
                }
                waiter?.continuation.resume(throwing: CancellationError())
            }
        }

        /// Whether the descriptor is ready now, without waiting: an always-ready descriptor
        /// is, and a watched one when a `poll` that doesn't wait says so. Callers that get
        /// `false` call ``wait(cancellable:)``.
        func isReadyNow() -> Bool {
            backend == nil || readinessNow() == true
        }

        /// Whether the descriptor is ready now, from a `poll` that doesn't wait; `nil` when
        /// `poll` can't tell.
        private func readinessNow() -> Bool? {
            var entry = pollfd(fd: descriptor.rawValue, events: pollEvents, revents: 0)
            var result: CInt
            repeat {
                result = poll(&entry, 1, 0)
            } while result < 0 && errno == EINTR
            guard result >= 0 else { return nil }
            // An error, hang-up or invalid descriptor (POLLNVAL) is ready too:
            // the read or write that follows reports it without blocking.
            return result == 1
        }

        /// Wakes every waiter with ``MCPError/connectionClosed``, and returns once the backend
        /// no longer watches the descriptor, so its owner may close it.
        func close() async {
            let waiters = state.withLock { state -> [Waiter] in
                guard !state.isClosed else { return [] }
                state.isClosed = true
                state.armGeneration &+= 1
                switch backend {
                case .dispatchSource(let source):
                    source.cancel()
                    if !state.isRunning {
                        // The cancel handler of an inactive or suspended source runs once resumed.
                        state.isRunning = true
                        source.resume()
                    }
                case .poll(let monitor, let registrationID):
                    state.isRunning = false
                    monitor.unregister(id: registrationID)
                case nil:
                    break
                }
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters {
                waiter.continuation.resume(throwing: MCPError.connectionClosed)
            }
            switch backend {
            case .dispatchSource:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let isReleased = state.withLock { state in
                        if !state.isReleased { state.releaseWaiters.append(continuation) }
                        return state.isReleased
                    }
                    if isReleased { continuation.resume() }
                }
            case .poll(let monitor, let registrationID):
                await monitor.waitUntilReleased(id: registrationID)
            case nil:
                break
            }
        }

        /// The readiness callback: resumes the waiters and disarms until the next wait.
        private func descriptorIsReady(generation: UInt64? = nil) {
            let waiters = state.withLock { state -> [Waiter] in
                guard !state.isClosed else { return [] }
                if let generation, state.armGeneration != generation {
                    return []
                }
                if state.isRunning {
                    state.isRunning = false
                    if case .dispatchSource(let source) = backend {
                        source.suspend()
                    }
                }
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters {
                waiter.continuation.resume()
            }
        }

        /// The dispatch source's cancel handler.
        private func sourceIsReleased() {
            let waiters = state.withLock { state in
                state.isReleased = true
                defer { state.releaseWaiters = [] }
                return state.releaseWaiters
            }
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    extension StdioTransport: HeaderlessTransport {}
#elseif canImport(WinSDK)
    /// An implementation of the MCP stdio transport protocol for Windows.
    ///
    /// This transport implements the [stdio transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#stdio)
    /// specification from the Model Context Protocol, with the same API as on the other
    /// platforms.
    ///
    /// The stdio handles a client passes to a server are pipes opened for synchronous I/O:
    /// Windows can't wait until such a pipe is readable or writable, and an overlapped
    /// read or write needs a handle opened for it. So the transport reads and writes on
    /// two threads of its own with blocking `ReadFile` and `WriteFile` calls, which never
    /// hold a Swift concurrency thread. ``disconnect()`` ends a call that is waiting with
    /// `CancelSynchronousIo`. A file or a device such as `NUL` is read and written the
    /// same way.
    ///
    /// A received message longer than `maximumMessageLength` (16 MiB by default) ends
    /// the receive stream with `internalError`. The end of the input finishes the receive
    /// stream normally; bytes after the last newline are discarded, and their count is logged
    /// as a warning. A read that fails finishes the stream with ``MCPError/transportError(_:)``.
    /// A send to a pipe whose reader has closed throws ``MCPError/transportError(_:)`` with
    /// `EPIPE`, as on the other platforms.
    ///
    /// The handles must be opened for synchronous I/O, that is without `FILE_FLAG_OVERLAPPED`.
    /// `input` and `output` must not share one handle, such as a duplex pipe's: Windows runs
    /// the synchronous calls on it one at a time, so a send would wait for the pending read.
    public actor StdioTransport: Transport {
        let maximumMessageLength: Int
        private let input: FileDescriptor
        private let output: FileDescriptor
        /// Logger instance for transport-related events
        public nonisolated let logger: Logger

        private var isConnected = false
        /// Whether ``disconnect()`` ran: the transport cannot connect again.
        private var isClosed = false
        /// The teardown ``disconnect()`` started, while it runs. Concurrent calls wait for it.
        private var disconnectTask: Task<Void, Never>?
        /// The threads, from ``connect()`` until ``disconnect()`` has stopped them.
        private(set) var reader: IOThread?
        private(set) var writer: IOThread?
        /// Set by ``disconnect()`` before it cancels the threads' I/O, so a read or write
        /// that the cancellation ended, or that hasn't started yet, stops.
        private let closing = Closing()
        private let readCounts = ReadCounts()
        /// The `ReadFile` calls the read loop has made, those that failed included.
        var readCount: Int { readCounts.reads }
        /// The bytes the read loop has read. Tests use it to end a write where a read ends.
        var receivedByteCount: Int { readCounts.bytes }
        /// Optional hook run on the reader thread before each `ReadFile` call (for tests).
        private var beforeRead: (@Sendable () -> Void)?
        /// The sends in progress, including those waiting for their turn.
        private(set) var activeSends = 0
        private var sendsDrained: CheckedContinuation<Void, Never>?
        /// Whether a send holds the output. The others wait in `sendWaiters`, oldest first.
        private var isSending = false
        private var sendWaiters: [(id: UInt64, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        private var nextSendWaiterID: UInt64 = 0
        private let messageStream: AsyncThrowingStream<Data, Swift.Error>
        private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

        static let maxMessageLength = ServerSentEventParser.maxLineLength

        static let messageTooLong = "Message longer than 16 MiB"

        static func messageTooLong(limit: Int) -> String {
            limit == maxMessageLength ? messageTooLong : "Message longer than \(limit) bytes"
        }

        /// Installs a test hook that runs between the read loop's check of `closing` and its
        /// `ReadFile` call. Call it before ``connect()``.
        func setBeforeRead(_ hook: @escaping @Sendable () -> Void) {
            beforeRead = hook
        }

        /// Creates a new stdio transport with the specified file descriptors.
        ///
        /// - Parameters:
        ///   - input: File descriptor for reading (defaults to standard input).
        ///   - output: File descriptor for writing (defaults to standard output).
        ///   - maximumMessageLength: The most bytes a received message may hold; a longer one
        ///     ends the receive stream with `internalError`. Defaults to 16 MiB. Pass `Int.max`
        ///     for no limit. Must be positive.
        ///   - logger: Optional logger instance for transport events.
        public init(
            input: FileDescriptor = FileDescriptor.standardInput,
            output: FileDescriptor = FileDescriptor.standardOutput,
            maximumMessageLength: Int = 16 << 20,
            logger: Logger? = nil
        ) {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            self.maximumMessageLength = maximumMessageLength
            self.input = input
            self.output = output
            self.logger =
                logger
                ?? Logger(
                    label: "mcp.transport.stdio",
                    factory: { _ in SwiftLogNoOpLogHandler() })

            var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
            self.messageStream = AsyncThrowingStream { continuation = $0 }
            self.messageContinuation = continuation
        }

        /// Stops the threads of a transport that is released without ``disconnect()``. It
        /// cannot wait for them, so a read may still be ending when this returns.
        deinit {
            closing.set()
            messageContinuation.finish()
            // A send in progress retains the transport, so the writer has nothing to end.
            writer?.stop()
            if let reader {
                reader.stop()
                Task.detached { await reader.cancelUntilIdle() }
            }
        }

        /// Establishes connection with the transport and starts reading.
        ///
        /// - Throws: ``MCPError/transportError(_:)`` when a descriptor is not open or a
        ///   thread cannot be started, ``MCPError/alreadyConnected`` when the transport is
        ///   already connected, and ``MCPError/connectionClosed`` after ``disconnect()``.
        public func connect() async throws {
            guard !isConnected else {
                throw MCPError.alreadyConnected
            }
            guard !isClosed else {
                throw MCPError.connectionClosed
            }

            let inputHandle = try Self.handle(of: input)
            // Fails now rather than at the first send when the output isn't open.
            _ = try Self.handle(of: output)
            let reader = try IOThread()
            let writer: IOThread
            do {
                writer = try IOThread()
            } catch {
                reader.stop()
                throw error
            }
            self.reader = reader
            self.writer = writer
            isConnected = true
            logger.debug("Transport connected successfully")

            reader.submit {
                [closing, readCounts, beforeRead, logger, maximumMessageLength, messageContinuation] in
                Self.readLoop(
                    from: inputHandle, closing: closing, counts: readCounts, beforeRead: beforeRead,
                    logger: logger, maximumMessageLength: maximumMessageLength,
                    continuation: messageContinuation)
            }
        }

        /// The Win32 handle behind `descriptor`.
        private static func handle(of descriptor: FileDescriptor) throws -> Win32Handle {
            // An invalid descriptor makes `_get_osfhandle` call the CRT's invalid parameter
            // handler, which ends the process by default. A no-op handler on this thread
            // makes the call return -1 instead.
            let previous = _set_thread_local_invalid_parameter_handler { _, _, _, _, _ in }
            let raw = _get_osfhandle(descriptor.rawValue)
            _ = _set_thread_local_invalid_parameter_handler(previous)
            guard raw != -1, raw != -2, let handle = HANDLE(bitPattern: raw) else {
                throw MCPError.transportError(Errno.badFileDescriptor)
            }
            return Win32Handle(value: handle)
        }

        /// Whether `handle` is an anonymous or a named pipe. `GetFileType` is less exact: it
        /// reports other kinds of handle as a pipe too.
        private static func isPipe(_ handle: Win32Handle) -> Bool {
            GetNamedPipeInfo(handle.value, nil, nil, nil, nil)
        }

        /// Logs the end of the input, and the size of an unterminated message before it.
        private static func logEndOfInput(discarding count: Int, logger: Logger) {
            if count == 0 {
                logger.notice("EOF received")
            } else {
                logger.warning(
                    "EOF received with unterminated bytes",
                    metadata: ["discardedBytes": "\(count)"])
            }
        }

        /// Reads `handle` until its end, an error or ``disconnect()``, and yields each
        /// newline-delimited message. Runs on the reader thread.
        private static func readLoop(
            from handle: Win32Handle,
            closing: Closing,
            counts: ReadCounts,
            beforeRead: (@Sendable () -> Void)?,
            logger: Logger,
            maximumMessageLength: Int,
            continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
        ) {
            let bufferSize = 65536
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            var pendingData = Data()
            var searched = 0
            var failure: MCPError?

            while !closing.isSet {
                beforeRead?()
                var bytesRead: DWORD = 0
                let succeeded = buffer.withUnsafeMutableBytes { pointer in
                    ReadFile(handle.value, pointer.baseAddress, DWORD(bufferSize), &bytesRead, nil)
                }
                let error = succeeded ? DWORD(ERROR_SUCCESS) : GetLastError()
                counts.record(bytes: Int(bytesRead))
                // ERROR_MORE_DATA: the buffer holds the first part of a message of a
                // message-mode pipe, and the next read returns more of it.
                if !succeeded, error != DWORD(ERROR_MORE_DATA) {
                    if closing.isSet {
                        break
                    }
                    // The writer closed its end of the pipe: the end of the input.
                    if error == DWORD(ERROR_BROKEN_PIPE) || error == DWORD(ERROR_HANDLE_EOF) {
                        logEndOfInput(discarding: pendingData.count, logger: logger)
                        break
                    }
                    logger.error("Read error occurred", metadata: ["error": "\(error)"])
                    failure = .transportError(Win32Error(code: error))
                    break
                }
                if bytesRead == 0 {
                    // On a pipe, the peer wrote zero bytes: more may follow.
                    if isPipe(handle) {
                        continue
                    }
                    // A file at its end.
                    logEndOfInput(discarding: pendingData.count, logger: logger)
                    break
                }

                pendingData.append(contentsOf: buffer[..<Int(bytesRead)])

                var tooLong = false
                while true {
                    let unsearched = pendingData[(pendingData.startIndex + searched)...]
                    guard let newlineIndex = unsearched.firstIndex(of: UInt8(ascii: "\n")) else {
                        searched = pendingData.count
                        break
                    }
                    // A client that writes Windows line endings ends each message with CR LF.
                    // The CR is not part of the message, so it doesn't count toward the limit.
                    let endsWithCRLF = pendingData[..<newlineIndex].last == UInt8(ascii: "\r")
                    let messageEnd = endsWithCRLF ? newlineIndex - 1 : newlineIndex
                    guard messageEnd - pendingData.startIndex <= maximumMessageLength else {
                        tooLong = true
                        break
                    }
                    let message: Data
                    if newlineIndex + 1 == pendingData.endIndex, pendingData.startIndex == 0 {
                        // The common case, a single message: hand it off without copying.
                        pendingData.removeLast(pendingData.endIndex - messageEnd)
                        message = pendingData
                        pendingData = Data()
                    } else {
                        message = Data(pendingData[..<messageEnd])
                        pendingData = pendingData[(newlineIndex + 1)...]
                    }
                    searched = 0
                    if !message.isEmpty {
                        logger.trace("Message received", metadata: ["size": "\(message.count)"])
                        continuation.yield(message)
                    }
                }
                // The LF of a CR LF may still be to come.
                let endsWithCR = pendingData.last == UInt8(ascii: "\r")
                let pendingLength = endsWithCR ? pendingData.count - 1 : pendingData.count
                if tooLong || pendingLength > maximumMessageLength {
                    logger.error(
                        "Received a message longer than the limit",
                        metadata: ["limit": "\(maximumMessageLength)"])
                    failure = .internalError(Self.messageTooLong(limit: maximumMessageLength))
                    break
                }
                if pendingData.startIndex != 0 {
                    pendingData = pendingData.isEmpty ? Data() : Data(pendingData)
                }
            }

            if let failure {
                continuation.finish(throwing: failure)
            } else {
                continuation.finish()
            }
        }

        /// Disconnects from the transport.
        ///
        /// This ends a read or a send that is waiting, stops the transport's threads and
        /// finishes the stream ``receive()`` returns. It leaves the descriptors open. Every
        /// call returns once no thread uses the descriptors, so the caller may close them.
        public func disconnect() async {
            if let disconnectTask {
                await disconnectTask.value
                return
            }
            guard !isClosed else { return }
            isClosed = true
            guard isConnected else {
                messageContinuation.finish()
                return
            }
            isConnected = false
            closing.set()

            let reader = reader
            let writer = writer
            // A task of its own, so that a cancelled caller doesn't cancel the teardown.
            let cleanup = Task {
                await reader?.cancelUntilIdle()
                await writer?.cancelUntilIdle()
                if activeSends > 0 {
                    await withCheckedContinuation { continuation in
                        sendsDrained = continuation
                    }
                }
                reader?.stop()
                writer?.stop()
                self.reader = nil
                self.writer = nil
                messageContinuation.finish()
            }
            disconnectTask = cleanup
            await cleanup.value
            disconnectTask = nil
            logger.debug("Transport disconnected")
        }

        /// Sends a message over the transport.
        ///
        /// Concurrent sends write their messages one at a time, in the order they were
        /// called. A send that started writing finishes its message even if its task is
        /// cancelled; only ``disconnect()`` ends it.
        ///
        /// - Throws: ``MCPError/connectionClosed`` after ``disconnect()``,
        ///   ``MCPError/notConnected`` before ``connect()``, `CancellationError` if the task
        ///   is cancelled before the message is written, or ``MCPError/transportError(_:)``
        ///   with the error of the write.
        public func send(_ message: Data, options: TransportSendOptions) async throws {
            guard !isClosed else {
                throw MCPError.connectionClosed
            }
            guard isConnected, let writer else {
                throw MCPError.notConnected
            }
            activeSends += 1
            defer {
                activeSends -= 1
                if activeSends == 0 {
                    sendsDrained?.resume()
                    sendsDrained = nil
                }
            }
            // Cancellation ends a send only while it waits for its turn: once it has the
            // output, it writes, as a POSIX send that finds room does.
            try await acquireOutput()
            defer { releaseOutput() }
            guard isConnected else {
                throw MCPError.connectionClosed
            }

            let outputHandle = try Self.handle(of: output)
            var newlineTerminated = message
            newlineTerminated.append(UInt8(ascii: "\n"))
            let line = newlineTerminated
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Swift.Error>) in
                writer.submit { [closing] in
                    continuation.resume(with: Self.write(line, to: outputHandle, closing: closing))
                }
            }
        }

        /// Writes all of `data` to `handle`. Runs on the writer thread.
        private static func write(
            _ data: Data, to handle: Win32Handle, closing: Closing
        ) -> Result<Void, Swift.Error> {
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    if closing.isSet {
                        return .failure(MCPError.connectionClosed)
                    }
                    var written: DWORD = 0
                    let chunk = DWORD(clamping: buffer.count - offset)
                    let start = buffer.baseAddress! + offset
                    guard WriteFile(handle.value, start, chunk, &written, nil) else {
                        let error = GetLastError()
                        if closing.isSet {
                            return .failure(MCPError.connectionClosed)
                        }
                        // The reader closed the pipe. Callers can match this error on every
                        // platform, unlike a Win32 code.
                        if error == DWORD(ERROR_BROKEN_PIPE) || error == DWORD(ERROR_NO_DATA) {
                            return .failure(MCPError.transportError(Errno.brokenPipe))
                        }
                        return .failure(MCPError.transportError(Win32Error(code: error)))
                    }
                    // A full pipe in the legacy PIPE_NOWAIT mode: trying again would spin. The
                    // call succeeded, so GetLastError() has no code for this.
                    guard written > 0 else {
                        return .failure(
                            MCPError.transportError(Win32Error(code: DWORD(ERROR_WRITE_FAULT))))
                    }
                    offset += Int(written)
                }
                return .success(())
            }
        }

        /// Waits until no other send holds the output, then takes it.
        private func acquireOutput() async throws {
            guard isSending else {
                isSending = true
                return
            }
            let id = nextSendWaiterID
            nextSendWaiterID &+= 1
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    sendWaiters.append((id: id, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelSendWaiter(id) }
            }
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
            guard let index = sendWaiters.firstIndex(where: { $0.id == id }) else { return }
            sendWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }

        /// Receives messages from the transport.
        ///
        /// Every call returns the same stream; iterate it from one task only. It finishes at
        /// the end of the input and at ``disconnect()``.
        public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
            return messageStream
        }
    }

    /// A Win32 error code, from `GetLastError`.
    struct Win32Error: Swift.Error, CustomStringConvertible {
        let code: DWORD

        var description: String { "Win32 error \(code)" }
    }

    /// A Win32 handle the transport passes to its threads. The transport doesn't own it:
    /// the handles belong to the descriptors, which stay open until after ``disconnect()``.
    ///
    /// `@unchecked Sendable` because `HANDLE` is a pointer. It is safe: the value is
    /// immutable and never dereferenced, only passed to Win32 calls, which any thread may make.
    struct Win32Handle: @unchecked Sendable {
        let value: HANDLE
    }

    /// A flag that is set once.
    final class Closing: Sendable {
        private let value = Atomic(false)

        var isSet: Bool { value.load(ordering: .acquiring) }

        func set() { value.store(true, ordering: .releasing) }
    }

    /// The reads the read loop has made and the bytes they read, for tests.
    final class ReadCounts: Sendable {
        private let readCount = Atomic(0)
        private let byteCount = Atomic(0)

        var reads: Int { readCount.load(ordering: .acquiring) }
        var bytes: Int { byteCount.load(ordering: .acquiring) }

        func record(bytes: Int) {
            byteCount.add(bytes, ordering: .releasing)
            readCount.add(1, ordering: .releasing)
        }
    }

    /// A thread of its own that runs jobs one after another, so their blocking calls
    /// never hold a Swift concurrency thread. ``cancelUntilIdle()`` ends a blocking `ReadFile`
    /// or `WriteFile` a job is in.
    ///
    /// `@unchecked Sendable` because of its two handles. It is safe: `state` is guarded by
    /// its `Mutex`, `semaphore` is immutable, and `thread` is set once, before `init` returns.
    /// The new thread doesn't use `thread`, and `deinit` closes both handles once nothing
    /// else references the object.
    final class IOThread: @unchecked Sendable {
        private struct State {
            var jobs: [@Sendable () -> Void] = []
            var isRunningJob = false
            var isStopped = false
        }

        private final class Box {
            let thread: IOThread
            init(_ thread: IOThread) { self.thread = thread }
        }

        private let state = Mutex(State())
        private let cancelCount = Atomic(0)
        /// The calls to `CancelSynchronousIo` made so far, for tests.
        var cancelAttempts: Int { cancelCount.load(ordering: .acquiring) }
        private let skippedPauseCount = Atomic(0)
        /// The pauses of ``cancelUntilIdle()`` that ended at once because its task was
        /// cancelled, for tests.
        var skippedPauses: Int { skippedPauseCount.load(ordering: .acquiring) }
        /// Counts the jobs to run, and wakes the thread on ``stop()``.
        private let semaphore: HANDLE
        /// The thread, set once in `init` and closed in `deinit`. The running thread retains
        /// this object, so the handle stays valid until the thread has left ``run()``.
        private var thread: HANDLE?

        init() throws {
            guard let semaphore = CreateSemaphoreW(nil, 0, LONG.max, nil) else {
                throw MCPError.transportError(Win32Error(code: GetLastError()))
            }
            self.semaphore = semaphore
            let box = Unmanaged.passRetained(Box(self))
            guard
                let thread = CreateThread(
                    nil, 0,
                    { parameter in
                        let box = Unmanaged<Box>.fromOpaque(parameter!).takeRetainedValue()
                        box.thread.run()
                        return 0
                    },
                    box.toOpaque(), 0, nil)
            else {
                // Read first, as a later call may change it. `deinit` closes the semaphore.
                let error = GetLastError()
                box.release()
                throw MCPError.transportError(Win32Error(code: error))
            }
            self.thread = thread
        }

        deinit {
            if let thread {
                CloseHandle(thread)
            }
            CloseHandle(semaphore)
        }

        /// Whether the thread has no job running or waiting.
        var isIdle: Bool {
            state.withLock { !$0.isRunningJob && $0.jobs.isEmpty }
        }

        func submit(_ job: @escaping @Sendable () -> Void) {
            state.withLock { $0.jobs.append(job) }
            ReleaseSemaphore(semaphore, 1, nil)
        }

        /// Ends a blocking call the thread is in. Does nothing when it isn't in one.
        private func cancelIO() {
            if let thread {
                CancelSynchronousIo(thread)
                cancelCount.add(1, ordering: .releasing)
            }
        }

        /// Ends the thread's blocking calls until it is idle. `CancelSynchronousIo` only ends
        /// a call that has started, so one cancellation could come too early. The jobs must
        /// stop on their own after it, and the calling task must not be cancelled, or this
        /// doesn't pause between attempts.
        func cancelUntilIdle() async {
            while !isIdle {
                cancelIO()
                do {
                    try await Task.sleep(for: .milliseconds(1))
                } catch {
                    skippedPauseCount.add(1, ordering: .releasing)
                }
            }
        }

        /// Lets the thread exit once its jobs are done.
        func stop() {
            state.withLock { $0.isStopped = true }
            ReleaseSemaphore(semaphore, 1, nil)
        }

        private func run() {
            while true {
                WaitForSingleObject(semaphore, INFINITE)
                let job: (@Sendable () -> Void)? = state.withLock { state in
                    if state.jobs.isEmpty {
                        return nil
                    }
                    state.isRunningJob = true
                    return state.jobs.removeFirst()
                }
                guard let job else {
                    if state.withLock({ $0.isStopped }) {
                        return
                    }
                    continue
                }
                job()
                state.withLock { $0.isRunningJob = false }
            }
        }
    }

    extension StdioTransport: HeaderlessTransport {}
#endif
