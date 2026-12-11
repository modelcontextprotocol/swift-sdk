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
    /// The transport never changes the descriptors' flags: it works with blocking and
    /// non-blocking descriptors alike. On a pipe, a socket or a terminal it waits until the
    /// descriptor is ready before each read and write; the wait blocks no thread, and
    /// ``disconnect()`` ends a read or a send that is waiting. A regular file, or a device
    /// such as `/dev/null`, is read and written directly. The read or write itself runs on the
    /// transport's actor, so on a blocking descriptor that another process reads or writes too,
    /// or on a terminal that reports room for less than `PIPE_BUF` bytes, one call can block,
    /// and the transport waits for it.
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
    ///   glibc (Ubuntu, Debian, Fedora, CentOS, RHEL), and the static Linux SDK (musl).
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
        private var readTask: Task<Void, Never>?
        private var disconnectTask: Task<Void, Never>?
        /// The queue the readiness sources of both descriptors run their handlers on.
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
        /// reading loop. It doesn't change the descriptors' flags.
        ///
        /// - Throws: ``MCPError/transportError(_:)`` when a descriptor is not open,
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
                        logger.error("Read error occurred", metadata: ["error": "\(error)"])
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
        /// the descriptors open, with their flags unchanged. Calling it again, or before
        /// ``connect()``, leaves the transport closed.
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
                do {
                    let remainingMessage = messageCount - messageOffset
                    let written: Int
                    if remainingMessage == 0 {
                        var newline: UInt8 = UInt8(ascii: "\n")
                        written = try withUnsafeBytes(of: &newline) { buffer in
                            try output.write(buffer)
                        }
                        if written > 0 {
                            newlineWritten = true
                        }
                    } else if !isBlocking || remainingMessage + 1 <= Self.blockingWriteLength {
                        written = try Self.writeWithNewline(
                            to: output, message: message, offset: messageOffset)
                        if written > remainingMessage {
                            messageOffset = messageCount
                            newlineWritten = true
                        } else {
                            messageOffset += written
                        }
                    } else {
                        let start = message.startIndex + messageOffset
                        let end = start + Self.blockingWriteLength
                        written = try message[start..<end].withUnsafeBytes { buffer in
                            try output.write(buffer)
                        }
                        messageOffset += written
                    }
                    if written == 0 {
                        wouldBlock = true
                        isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
                        continue
                    }
                    bytesSinceYield += written
                    wouldBlock = false
                } catch let error where Self.wouldBlock(error) {
                    wouldBlock = true
                    isBlocking = writable.waitsForReadiness && !Self.isNonBlocking(output)
                } catch {
                    throw MCPError.transportError(error)
                }
            }
        }

        /// Writes `message[offset...]` followed by `\n` in a single scatter-gather `writev`
        /// call, avoiding copying `message`. Retries on `EINTR` like `FileDescriptor.write`.
        private static func writeWithNewline(
            to descriptor: FileDescriptor,
            message: Data,
            offset: Int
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
                                let written = writev(descriptor.rawValue, ptr, 2)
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

    // MARK: - DescriptorReadiness

    /// Waits until a descriptor can be read or written, without changing its flags.
    ///
    /// A pipe, a socket or a terminal is watched by a dispatch source, created once and kept
    /// suspended while nobody waits, so an idle descriptor costs no wake-ups. A `poll` that
    /// doesn't wait checks the descriptor before each wait and after each wake-up. Other
    /// descriptors are always ready: POSIX `select` reports a regular file ready, kqueue never
    /// reports one at its end ready, and epoll refuses regular files and devices such as
    /// /dev/null, whose reads and writes don't block.
    // @unchecked Sendable: `source` is a dispatch source, which libdispatch lets any thread
    // resume, suspend and cancel; this class calls those only while it holds `state`, so the
    // source's suspend count stays balanced. Every mutable field is in `state`, behind a Mutex.
    final class DescriptorReadiness: @unchecked Sendable {
        /// Whether to wait until the descriptor can be read, or written.
        enum Direction {
            case read
            case write
        }

        private struct Waiter {
            let id: UInt64
            let continuation: CheckedContinuation<Void, any Swift.Error>
            let isCancellable: Bool
        }

        private struct State {
            var waiters: [Waiter] = []
            var nextWaiterID: UInt64 = 0
            /// Whether the source is resumed. A new source is inactive, which `resume()` ends
            /// as it ends a suspension.
            var isRunning = false
            var isClosed = false
            /// Whether the source no longer watches the descriptor: its cancel handler ran.
            var isReleased = false
            var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        }

        private let descriptor: FileDescriptor
        private let direction: Direction
        private let queue: DispatchQueue
        /// The source, or `nil` for a descriptor that is always ready.
        private let source: (any DispatchSourceProtocol)?
        private let state = Mutex(State())

        /// Whether the descriptor is watched for readiness, rather than always ready.
        var waitsForReadiness: Bool { source != nil }

        /// Creates a waiter for `descriptor`, whose source runs its handlers on `queue`.
        ///
        /// - Throws: ``MCPError/transportError(_:)`` when the descriptor is not open.
        init(_ descriptor: FileDescriptor, for direction: Direction, queue: DispatchQueue) throws {
            var status = stat()
            guard fstat(descriptor.rawValue, &status) == 0 else {
                throw MCPError.transportError(Errno(rawValue: errno))
            }
            let type = status.st_mode & mode_t(S_IFMT)
            let watched =
                type == mode_t(S_IFIFO) || type == mode_t(S_IFSOCK) || isatty(descriptor.rawValue) == 1
            self.descriptor = descriptor
            self.direction = direction
            self.queue = queue
            guard watched else {
                self.source = nil
                state.withLock { $0.isReleased = true }
                return
            }
            let source: any DispatchSourceProtocol =
                switch direction {
                case .read: DispatchSource.makeReadSource(fileDescriptor: descriptor.rawValue, queue: queue)
                case .write: DispatchSource.makeWriteSource(fileDescriptor: descriptor.rawValue, queue: queue)
                }
            self.source = source
            source.setEventHandler { [weak self] in self?.descriptorIsReady() }
            source.setCancelHandler { [weak self] in self?.sourceIsReleased() }
        }

        deinit {
            // `close()` normally ran. A source must not be released while inactive or
            // suspended, so end both.
            state.withLock { state in
                guard !state.isClosed else { return }
                state.isClosed = true
                source?.cancel()
                if !state.isRunning {
                    state.isRunning = true
                    source?.resume()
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
            guard source != nil else {
                try state.withLock { state in
                    if state.isClosed { throw MCPError.connectionClosed }
                }
                if afterWouldBlock {
                    // An unwatched non-blocking descriptor returning EAGAIN has no dispatch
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

        /// Returns at the source's next event.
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
                            source?.resume()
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
                        source?.suspend()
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
            source == nil || readinessNow() == true
        }

        /// Whether the descriptor is ready now, from a `poll` that doesn't wait; `nil` when
        /// `poll` can't tell.
        private func readinessNow() -> Bool? {
            let events = direction == .read ? POLLIN : POLLOUT
            var entry = pollfd(fd: descriptor.rawValue, events: Int16(events), revents: 0)
            var result: CInt
            repeat {
                result = poll(&entry, 1, 0)
            } while result < 0 && errno == EINTR
            guard result >= 0 else { return nil }
            // An error, hang-up or invalid descriptor (POLLNVAL) is ready too:
            // the read or write that follows reports it without blocking.
            return result == 1
        }

        /// Wakes every waiter with ``MCPError/connectionClosed``, and returns once the source
        /// no longer watches the descriptor, so its owner may close it.
        func close() async {
            let waiters = state.withLock { state -> [Waiter] in
                guard !state.isClosed else { return [] }
                state.isClosed = true
                source?.cancel()
                if !state.isRunning {
                    // The cancel handler of an inactive or suspended source runs once resumed.
                    state.isRunning = true
                    source?.resume()
                }
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters {
                waiter.continuation.resume(throwing: MCPError.connectionClosed)
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let isReleased = state.withLock { state in
                    if !state.isReleased { state.releaseWaiters.append(continuation) }
                    return state.isReleased
                }
                if isReleased { continuation.resume() }
            }
        }

        /// The source's event handler: resumes the waiters and suspends the source until the
        /// next wait.
        private func descriptorIsReady() {
            let waiters = state.withLock { state -> [Waiter] in
                guard !state.isClosed else { return [] }
                if state.isRunning {
                    state.isRunning = false
                    source?.suspend()
                }
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters {
                waiter.continuation.resume()
            }
        }

        /// The source's cancel handler.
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
#endif
