import Foundation
import Testing

#if canImport(Darwin)
    import Darwin.POSIX
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

@testable import MCP

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@Suite("Stdio Transport Tests")
struct StdioTransportTests {
    @Test("Connection")
    func testStdioTransportConnection() async throws {
        let (input, _) = try FileDescriptor.pipe()
        let (_, output) = try FileDescriptor.pipe()
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        await transport.disconnect()
    }

    @Test("Disconnect restores file descriptor blocking mode")
    func testDisconnectRestoresBlockingMode() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }

        let inputFlags = fcntl(input.rawValue, F_GETFL)
        let outputFlags = fcntl(output.rawValue, F_GETFL)
        #expect(inputFlags & O_NONBLOCK == 0)
        #expect(outputFlags & O_NONBLOCK == 0)

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        #expect(fcntl(input.rawValue, F_GETFL) & O_NONBLOCK != 0)
        #expect(fcntl(output.rawValue, F_GETFL) & O_NONBLOCK != 0)

        await transport.disconnect()
        #expect(fcntl(input.rawValue, F_GETFL) & O_NONBLOCK == 0)
        #expect(fcntl(output.rawValue, F_GETFL) & O_NONBLOCK == 0)
    }

    @Test("Disconnect cancels a backpressured send before restoring descriptor flags")
    func testDisconnectDuringBackpressuredSend() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let send = Task { try await transport.send(Data(repeating: 65, count: 512 * 1024)) }
        try await Task.sleep(for: .milliseconds(50))

        await transport.disconnect()
        do {
            try await send.value
            Issue.record("Expected the incomplete send to fail on disconnect")
        } catch {
            // The caller must be released before the descriptor becomes blocking.
        }
        #expect(fcntl(output.rawValue, F_GETFL) & O_NONBLOCK == 0)
    }

    /// A frame larger than a pipe's buffer (64 KiB on Linux and macOS), padded with the
    /// `index`th letter.
    private static func largeFrame(_ index: Int) -> Data {
        let letter = Character(UnicodeScalar(UInt8(ascii: "a") + UInt8(index)))
        let padding = String(repeating: letter, count: 512 * 1024)
        return Data(#"{"index":\#(index),"padding":"\#(padding)"}"#.utf8)
    }

    private struct Frame: Decodable {
        let index: Int
        let padding: String
    }

    /// Reads `reader` until it has `count` bytes or reaches end of file, off the cooperative pool.
    private static func read(_ reader: FileDescriptor, upTo count: Int = .max) async throws -> Data {
        try await offThreadPool {
            var received = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while received.count < count {
                let read = try buffer.withUnsafeMutableBufferPointer { pointer in
                    try reader.read(into: UnsafeMutableRawBufferPointer(pointer))
                }
                if read == 0 { break }
                received.append(contentsOf: buffer[..<read])
            }
            return received
        }
    }

    @Test("Concurrent backpressured sends write whole frames in call order")
    func testConcurrentSendsDoNotInterleave() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // Nothing reads yet, so the first send fills the pipe and suspends mid-frame, and
        // each later one starts while it is.
        let frames = (0..<3).map(Self.largeFrame)
        var sends: [Task<Void, Swift.Error>] = []
        for frame in frames {
            sends.append(Task { try await transport.send(frame) })
            let count = sends.count
            #expect(await eventually { await transport.activeSends == count })
        }

        let received = Task { try await Self.read(reader) }
        let sent = await outcome(within: .seconds(30)) { [sends] in
            for send in sends { try await send.value }
        }
        #expect(!sent.didTimeOut)
        #expect(sent.error == nil)
        await transport.disconnect()
        // The reader returns at end of file.
        try output.close()

        let lines = try await received.value.split(
            separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        #expect(lines.count == frames.count + 1)
        #expect(lines.last?.isEmpty == true)
        for (index, frame) in frames.enumerated() where index < lines.count {
            #expect(lines[index] == frame, "Frame \(index) arrived torn or out of order")
            let decoded = try? JSONDecoder().decode(Frame.self, from: Data(lines[index]))
            #expect(decoded?.index == index)
        }
    }

    @Test("A send cancelled while it waits for its turn throws, and later sends still go out")
    func testCancelledWaitingSend() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        let first = Task { try await transport.send(Self.largeFrame(0)) }
        #expect(await eventually { await transport.activeSends == 1 })
        let cancelled = Task { try await transport.send(Self.largeFrame(1)) }
        #expect(await eventually { await transport.activeSends == 2 })
        // The first send still holds the output, so this one is released by cancellation.
        cancelled.cancel()
        let result = await outcome(within: .seconds(30)) { try await cancelled.value }
        #expect(result.error is CancellationError)

        let last = Data(#"{"index":2}"#.utf8)
        let third = Task { try await transport.send(last) }
        let expected = Self.largeFrame(0) + Data("\n".utf8) + last + Data("\n".utf8)
        let received = try await Self.read(reader, upTo: expected.count)
        try await first.value
        try await third.value
        #expect(received == expected)
        await transport.disconnect()
    }

    @Test("A send cancelled mid-frame finishes it before the next send writes")
    func testSendCancelledMidFrame() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // The count is only visible once the first send suspends. Nothing reads yet, so by
        // then it has filled the pipe with part of its frame and waits for room.
        let first = Task { try await transport.send(Self.largeFrame(0)) }
        #expect(await eventually { await transport.activeSends == 1 })
        let last = Data(#"{"index":2}"#.utf8)
        let second = Task { try await transport.send(last) }
        #expect(await eventually { await transport.activeSends == 2 })
        first.cancel()

        let received = Task { try await Self.read(reader) }
        let firstResult = await outcome(within: .seconds(30)) { try await first.value }
        let secondResult = await outcome(within: .seconds(30)) { try await second.value }
        #expect(!firstResult.didTimeOut)
        #expect(firstResult.error == nil, "The cancelled send wrote its whole frame")
        #expect(!secondResult.didTimeOut)
        #expect(secondResult.error == nil)
        await transport.disconnect()
        // The reader returns at end of file.
        try output.close()

        let read = await outcome(within: .seconds(30)) { try await received.value }
        guard case .returned(let data) = read else {
            Issue.record("Expected the reader to reach end of file, got \(read)")
            return
        }
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        // Before the fix the cancelled send stopped mid-frame, and the next frame was
        // written straight after it on the same line.
        #expect(lines == [Self.largeFrame(0), last, Data()])
    }

    /// A line of exactly 512 bytes, newline included. A pipe takes a write of at most
    /// `PIPE_BUF` bytes (512 on macOS, 4096 on Linux) whole, or fails it with `EAGAIN`.
    private static func atomicLine(_ key: String) -> Data {
        let prefix = #"{"\#(key)":""#
        let suffix = "\"}\n"
        let padding = String(
            repeating: "x", count: 512 - prefix.utf8.count - suffix.utf8.count)
        return Data((prefix + padding + suffix).utf8)
    }

    @Test("A send cancelled before it writes anything leaves the output to the next send")
    func testSendCancelledBeforeWriting() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // `connect()` made `output` nonblocking. Fill the pipe with lines of the size the
        // cancelled send writes, so that send gets `EAGAIN` before its first byte.
        let filler = Self.atomicLine("filler")
        var filled = Data()
        while true {
            do {
                let written = try filler.withUnsafeBytes { try output.write($0) }
                #expect(written == filler.count)
                filled += filler
            } catch let error where MCPError.isResourceTemporarilyUnavailable(error) {
                break
            }
        }

        let cancelled = Task { try await transport.send(Self.atomicLine("cancelled").dropLast()) }
        #expect(await eventually { await transport.activeSends == 1 })
        cancelled.cancel()
        let result = await outcome(within: .seconds(30)) { try await cancelled.value }
        #expect(result.error is CancellationError)

        let last = Data(#"{"index":2}"#.utf8)
        let next = Task { try await transport.send(last) }
        let received = Task { try await Self.read(reader) }
        let sent = await outcome(within: .seconds(30)) { try await next.value }
        #expect(!sent.didTimeOut)
        #expect(sent.error == nil)
        await transport.disconnect()
        // The reader returns at end of file.
        try output.close()

        let read = await outcome(within: .seconds(30)) { try await received.value }
        guard case .returned(let data) = read else {
            Issue.record("Expected the reader to reach end of file, got \(read)")
            return
        }
        #expect(data == filled + last + Data("\n".utf8))
    }

    @Test("Disconnect ends a cancelled send that is finishing its message")
    func testDisconnectEndsCancelledSendMidFrame() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // Nothing reads, so the cancelled send can't finish its frame.
        let send = Task { try await transport.send(Self.largeFrame(0)) }
        #expect(await eventually { await transport.activeSends == 1 })
        send.cancel()

        let disconnected = await outcome(within: .seconds(30)) { await transport.disconnect() }
        #expect(!disconnected.didTimeOut)
        let result = await outcome(within: .seconds(30)) { try await send.value }
        guard case .transportError(let underlying) = result.mcpError else {
            Issue.record("Expected the send to fail with a transport error, got \(result)")
            return
        }
        #expect(underlying as? Errno == Errno(rawValue: ENOTCONN))
        #expect(await transport.activeSends == 0)
    }

    @Test("Disconnect releases sends waiting for their turn")
    func testDisconnectReleasesWaitingSends() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        var sends: [Task<Void, Swift.Error>] = []
        for index in 0..<3 {
            sends.append(Task { try await transport.send(Self.largeFrame(index)) })
            let count = sends.count
            #expect(await eventually { await transport.activeSends == count })
        }

        let disconnected = await outcome(within: .seconds(30)) { await transport.disconnect() }
        #expect(!disconnected.didTimeOut)
        // Nothing reads, so no frame finishes: the first send stops mid-frame and the
        // others never start writing.
        for (index, send) in sends.enumerated() {
            let result = await outcome(within: .seconds(30)) { try await send.value }
            guard case .transportError(let underlying) = result.mcpError else {
                Issue.record("Expected send \(index) to fail with a transport error, got \(result)")
                continue
            }
            #expect(underlying as? Errno == Errno(rawValue: ENOTCONN), "Send \(index)")
        }
        #expect(await transport.activeSends == 0)
    }

    @Test("Disconnect preserves an already nonblocking descriptor")
    func testDisconnectPreservesNonblockingMode() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let flags = fcntl(output.rawValue, F_GETFL)
        #expect(fcntl(output.rawValue, F_SETFL, flags | O_NONBLOCK) == 0)

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        await transport.disconnect()
        #expect(fcntl(input.rawValue, F_GETFL) & O_NONBLOCK == 0)
        #expect(fcntl(output.rawValue, F_GETFL) & O_NONBLOCK != 0)
    }

    @Test("Disconnect leaves a reused output descriptor unchanged")
    func testDisconnectDoesNotChangeReusedOutputDescriptor() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        let (replacementReader, replacementWriter) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? replacementReader.close()
            try? replacementWriter.close()
        }

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let replacementFlags = fcntl(replacementWriter.rawValue, F_GETFL)
        #expect(fcntl(replacementWriter.rawValue, F_SETFL, replacementFlags | O_NONBLOCK) == 0)

        // dup2 closes `output` and reuses its number in one step, so a test running in
        // parallel cannot be given that number in between.
        #expect(dup2(replacementWriter.rawValue, output.rawValue) == output.rawValue)
        defer { _ = close(output.rawValue) }

        await transport.disconnect()
        #expect(fcntl(output.rawValue, F_GETFL) & O_NONBLOCK != 0)
    }

    @Test("Connect and disconnect over a socket pair")
    func testSocketPair() async throws {
        // Node.js gives a child process socket pairs, not pipes, as stdin and stdout;
        // on Darwin their st_dev is negative.
        #if canImport(Glibc)
            let stream = Int32(SOCK_STREAM.rawValue)
        #else
            let stream = SOCK_STREAM
        #endif
        var input: [Int32] = [0, 0]
        var output: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, stream, 0, &input) == 0)
        #expect(socketpair(AF_UNIX, stream, 0, &output) == 0)
        defer { for fd in input + output { _ = close(fd) } }

        let transport = StdioTransport(
            input: FileDescriptor(rawValue: input[0]), output: FileDescriptor(rawValue: output[0]),
            logger: nil)
        try await transport.connect()
        try await transport.send(Data("{}".utf8))
        await transport.disconnect()
        #expect(fcntl(input[0], F_GETFL) & O_NONBLOCK == 0)
        #expect(fcntl(output[0], F_GETFL) & O_NONBLOCK == 0)
    }

    @Test("Failed connect restores the input descriptor mode")
    func testFailedConnectRestoresInputMode() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
        }

        let transport = StdioTransport(input: input, output: FileDescriptor(rawValue: -1), logger: nil)
        do {
            try await transport.connect()
            Issue.record("Expected connect to reject the closed output descriptor")
        } catch {
            #expect(fcntl(input.rawValue, F_GETFL) & O_NONBLOCK == 0)
        }
    }

    @Test("Send Message")
    func testStdioTransportSendMessage() async throws {
        let (reader, output) = try FileDescriptor.pipe()
        let (input, _) = try FileDescriptor.pipe()
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // Test sending a simple message
        let message = #"{"key":"value"}"#
        try await transport.send(message.data(using: .utf8)!)

        // Read and verify the output
        var buffer = [UInt8](repeating: 0, count: 1024)
        let bytesRead = try buffer.withUnsafeMutableBufferPointer { pointer in
            try reader.read(into: UnsafeMutableRawBufferPointer(pointer))
        }
        let data = Data(buffer[..<bytesRead])
        let expectedOutput = message.data(using: .utf8)! + "\n".data(using: .utf8)!
        #expect(data == expectedOutput)

        await transport.disconnect()
    }

    @Test("Receive Message")
    func testStdioTransportReceiveMessage() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (_, output) = try FileDescriptor.pipe()
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // Write test message to input pipe
        let message = ["key": "value"]
        let messageData = try JSONEncoder().encode(message) + "\n".data(using: .utf8)!
        try writer.writeAll(messageData)
        try writer.close()

        // Start receiving messages
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var iterator = stream.makeAsyncIterator()

        // Get first message
        let received = try await iterator.next()
        #expect(received == #"{"key":"value"}"#.data(using: .utf8)!)

        await transport.disconnect()
    }

    @Test("Read buffer releases parsed messages")
    func testReadBufferStaysBounded() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var iterator = stream.makeAsyncIterator()

        // Chunks end mid-message, so some reads leave a partial message buffered.
        let messageCount = 2000
        let bytes = Data(
            (0..<messageCount).map { #"{"jsonrpc":"2.0","id":\#($0),"method":"ping"}"# + "\n" }
                .joined().utf8)
        var written = 0
        var complete = 0
        var received = 0
        var largestSpan = 0
        while written < bytes.count {
            let chunk = bytes[written..<min(written + 3000, bytes.count)]
            try writer.writeAll(chunk)
            written += chunk.count
            complete += chunk.count(where: { $0 == UInt8(ascii: "\n") })
            while received < complete {
                _ = try await iterator.next()
                received += 1
            }
            largestSpan = max(largestSpan, await transport.receiveBufferSpan)
        }

        #expect(received == messageCount)
        // At most one read's remainder; before the fix this was every byte received.
        #expect(largestSpan <= 4096)
        await transport.disconnect()
    }

    /// Writes `bytes` to `writer` off the cooperative pool. The write end is made non-blocking, so
    /// a reader that stops early makes this throw after `limit` instead of blocking forever.
    private static func write(
        _ bytes: Data, to writer: FileDescriptor, within limit: Duration = .seconds(30)
    ) async throws {
        try await offThreadPool {
            let flags = fcntl(writer.rawValue, F_GETFL)
            guard flags >= 0, fcntl(writer.rawValue, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw Errno(rawValue: errno)
            }
            let deadline = ContinuousClock.now + limit
            var remaining = bytes[...]
            while !remaining.isEmpty {
                do {
                    let written = try remaining.withUnsafeBytes { try writer.write($0) }
                    remaining = remaining.dropFirst(written)
                } catch let error as Errno where error == .resourceTemporarilyUnavailable {
                    guard ContinuousClock.now < deadline else { throw Errno.timedOut }
                    // Wait until the pipe has room, for at most 100 ms between deadline checks.
                    var descriptor = pollfd(fd: writer.rawValue, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 100)
                }
            }
        }
    }

    @Test("A message read in many pieces is searched for its newline once")
    func testLongMessageIsSearchedOnce() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var iterator = stream.makeAsyncIterator()

        // 1 MiB of text takes at least 256 reads of 4096 bytes.
        let message = Data(
            (#"{"jsonrpc":"2.0","method":"note","params":{"text":""#
                + String(repeating: "a", count: 1 << 20) + #""}}"#).utf8)
        let writing = Task { try await Self.write(message + Data("\n".utf8), to: writer) }

        let received = try await iterator.next()
        try await writing.value
        let searched = await transport.searchedByteCount
        #expect(received == message)
        // Each byte once, the newline included. Before the fix each read searched the whole
        // buffer again, more than 100 MiB in all.
        #expect(searched == message.count + 1)
        await transport.disconnect()
    }

    @Test("A message longer than 16 MiB ends the receive stream")
    func testMessageOverLimitEndsStream() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        // One byte over the limit and no newline: the limit holds before a message ends.
        let bytes = Data(repeating: UInt8(ascii: "a"), count: StdioTransport.maxMessageLength + 1)
        let writing = Task { try await Self.write(bytes, to: writer) }

        // Before the fix the transport kept reading into its buffer and the stream stayed open.
        let result = await outcome(within: .seconds(30)) {
            for try await _ in stream {}
        }
        #expect(result.mcpError == .internalError(StdioTransport.messageTooLong))
        try await writing.value
        await transport.disconnect()
    }

    @Test("A message that ends past 16 MiB in the read that completes it ends the receive stream")
    func testCompletedMessageOverLimitEndsStream() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        let delivered = Counter()
        let receiving = Task {
            await outcome(within: .seconds(30)) {
                for try await _ in stream { await delivered.increment() }
            }
        }

        // The transport has read one byte less than the limit; the next read ends the message
        // one byte past it and carries the next message, which must not be delivered.
        let limit = StdioTransport.maxMessageLength
        try await Self.write(Data(repeating: UInt8(ascii: "a"), count: limit - 1), to: writer)
        #expect(await eventually { await transport.receiveBufferSpan == limit - 1 })
        try await Self.write(
            Data(("aa\n" + #"{"jsonrpc":"2.0","method":"ping","id":1}"# + "\n").utf8), to: writer)

        let result = await receiving.value
        let deliveredCount = await delivered.value
        #expect(result.mcpError == .internalError(StdioTransport.messageTooLong))
        #expect(deliveredCount == 0)
        await transport.disconnect()
    }

    @Test("A message of exactly 16 MiB is delivered")
    func testMessageAtLimitIsDelivered() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var iterator = stream.makeAsyncIterator()

        let message = Data(repeating: UInt8(ascii: "a"), count: StdioTransport.maxMessageLength)
        let writing = Task { try await Self.write(message + Data("\n".utf8), to: writer) }

        let received = try await iterator.next()
        try await writing.value
        #expect(received?.count == message.count)
        await transport.disconnect()
    }

    @Test("Invalid JSON")
    func testStdioTransportInvalidJSON() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (_, output) = try FileDescriptor.pipe()
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // Write invalid JSON to input pipe
        let invalidJSON = #"{ invalid json }"#
        try writer.writeAll(invalidJSON.data(using: .utf8)!)
        try writer.close()

        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var iterator = stream.makeAsyncIterator()

        _ = try await iterator.next()

        await transport.disconnect()
    }

    @Test("Send Error")
    func testStdioTransportSendError() async throws {
        let (input, _) = try FileDescriptor.pipe()
        let transport = StdioTransport(
            input: input,
            output: FileDescriptor(rawValue: -1),  // Invalid fd
            logger: nil
        )

        do {
            try await transport.connect()
            #expect(Bool(false), "Expected connect to throw an error")
        } catch {
            #expect(error is MCPError)
        }

        await transport.disconnect()
    }

    @Test("Receive Error")
    func testStdioTransportReceiveError() async throws {
        let (_, output) = try FileDescriptor.pipe()
        let transport = StdioTransport(
            input: FileDescriptor(rawValue: -1),  // Invalid fd
            output: output,
            logger: nil
        )

        do {
            try await transport.connect()
            #expect(Bool(false), "Expected connect to throw an error")
        } catch {
            #expect(error is MCPError)
        }

        await transport.disconnect()
    }
}
