import Dispatch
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

    /// Whether a descriptor a test hands the transport is blocking, as a pipe is when created,
    /// or non-blocking, as a parent process may leave it.
    enum DescriptorMode: CaseIterable, Sendable, CustomTestStringConvertible {
        case blocking
        case nonBlocking

        var testDescription: String { self == .blocking ? "blocking" : "non-blocking" }

        func apply(to descriptors: FileDescriptor...) {
            for descriptor in descriptors {
                let flags = fcntl(descriptor.rawValue, F_GETFL)
                let mode = self == .blocking ? flags & ~O_NONBLOCK : flags | O_NONBLOCK
                #expect(fcntl(descriptor.rawValue, F_SETFL, mode) == 0)
            }
        }
    }

    /// The status flags of `descriptor` that `F_SETFL` changes. Darwin also reports a flag of
    /// its own once a descriptor was written to (`FWASWRITTEN`), which no program sets.
    private static func statusFlags(_ descriptor: Int32) -> CInt {
        fcntl(descriptor, F_GETFL) & (O_NONBLOCK | O_APPEND)
    }

    @Test(
        "connect() and disconnect() leave the descriptors' flags unchanged",
        arguments: DescriptorMode.allCases)
    func testFlagsUnchanged(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        mode.apply(to: input, output)
        let inputFlags = Self.statusFlags(input.rawValue)
        let outputFlags = Self.statusFlags(output.rawValue)

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        try await transport.send(Data("{}".utf8))
        #expect(Self.statusFlags(input.rawValue) == inputFlags)
        #expect(Self.statusFlags(output.rawValue) == outputFlags)

        await transport.disconnect()
        #expect(Self.statusFlags(input.rawValue) == inputFlags)
        #expect(Self.statusFlags(output.rawValue) == outputFlags)

        // A connect() that fails on its output leaves the input as it was too.
        let failing = StdioTransport(input: input, output: FileDescriptor(rawValue: -1), logger: nil)
        await #expect(throws: MCPError.self) { try await failing.connect() }
        #expect(Self.statusFlags(input.rawValue) == inputFlags)
    }

    @Test("Disconnect releases a send waiting for room in the output", arguments: DescriptorMode.allCases)
    func testDisconnectDuringBackpressuredSend(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        mode.apply(to: output)

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        // Nothing reads, so the send fills the pipe and waits for room.
        let send = Task { try await transport.send(Data(repeating: 65, count: 512 * 1024)) }
        #expect(await eventually { await transport.activeSends == 1 })

        let disconnected = await outcome(within: .seconds(30)) { await transport.disconnect() }
        #expect(!disconnected.didTimeOut)
        let result = await outcome(within: .seconds(30)) { try await send.value }
        guard case .connectionClosed = result.mcpError else {
            Issue.record("Expected the incomplete send to fail with connectionClosed, got \(result)")
            return
        }
    }

    @Test("Disconnect releases a read waiting for input", arguments: DescriptorMode.allCases)
    func testDisconnectReleasesWaitingRead(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        mode.apply(to: input)

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        let receiving = Task { await outcome(within: .seconds(30)) { for try await _ in stream {} } }

        // The writer stays open and silent, so only disconnect() can end the read.
        let disconnected = await outcome(within: .seconds(30)) { await transport.disconnect() }
        #expect(!disconnected.didTimeOut)
        let received = await receiving.value
        #expect(!received.didTimeOut)
        #expect(received.error == nil)
        #expect(await transport.readCount == 0)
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

    @Test("A send cancelled mid-frame finishes it before the next send writes", arguments: DescriptorMode.allCases)
    func testSendCancelledMidFrame(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
        }
        mode.apply(to: output)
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

    @Test(
        "A send cancelled before it writes anything leaves the output to the next send",
        arguments: DescriptorMode.allCases)
    func testSendCancelledBeforeWriting(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        // Fill the pipe with lines of the size the cancelled send writes, so that send finds
        // no room before its first byte. Writing until `EAGAIN` needs a non-blocking output.
        DescriptorMode.nonBlocking.apply(to: output)
        let filler = Self.atomicLine("filler")
        var filled = Data()
        while true {
            do {
                let written = try filler.withUnsafeBytes { try output.write($0) }
                #expect(written == filler.count)
                filled += filler
            } catch let error as Errno where error == .resourceTemporarilyUnavailable {
                break
            }
        }
        mode.apply(to: output)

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
        guard case .connectionClosed = result.mcpError else {
            Issue.record("Expected the send to fail with connectionClosed, got \(result)")
            return
        }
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
            guard case .connectionClosed = result.mcpError else {
                Issue.record("Expected send \(index) to fail with connectionClosed, got \(result)")
                continue
            }
        }
        #expect(await transport.activeSends == 0)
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
        let inputFlags = Self.statusFlags(input[0])
        let outputFlags = Self.statusFlags(output[0])

        let transport = StdioTransport(
            input: FileDescriptor(rawValue: input[0]), output: FileDescriptor(rawValue: output[0]),
            logger: nil)
        try await transport.connect()
        let received: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var messages = received.makeAsyncIterator()
        try FileDescriptor(rawValue: input[1]).writeAll(Data("{\"a\":1}\n".utf8))
        #expect(try await messages.next() == Data("{\"a\":1}".utf8))
        try await transport.send(Data("{}".utf8))
        #expect(try await Self.read(FileDescriptor(rawValue: output[1]), upTo: 3) == Data("{}\n".utf8))
        await transport.disconnect()
        #expect(Self.statusFlags(input[0]) == inputFlags)
        #expect(Self.statusFlags(output[0]) == outputFlags)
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
    /// a reader that stops early makes this throw after `idleLimit` without progress (or `totalLimit`
    /// overall) instead of blocking forever.
    private static func write(
        _ bytes: Data, to writer: FileDescriptor,
        idleLimit: Duration = .seconds(30), totalLimit: Duration = .seconds(120)
    ) async throws {
        try await offThreadPool {
            let flags = fcntl(writer.rawValue, F_GETFL)
            guard flags >= 0, fcntl(writer.rawValue, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw Errno(rawValue: errno)
            }
            let hardDeadline = ContinuousClock.now + totalLimit
            var idleDeadline = ContinuousClock.now + idleLimit
            var remaining = bytes[...]
            while !remaining.isEmpty {
                do {
                    let written = try remaining.withUnsafeBytes { try writer.write($0) }
                    remaining = remaining.dropFirst(written)
                    if written > 0 {
                        idleDeadline = ContinuousClock.now + idleLimit
                    }
                } catch let error as Errno where error == .resourceTemporarilyUnavailable {
                    let now = ContinuousClock.now
                    guard now < idleDeadline, now < hardDeadline else { throw Errno.timedOut }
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
        let result = await outcome(within: .seconds(120)) {
            for try await _ in stream {}
        }
        #expect(result.mcpError == .internalError(StdioTransport.messageTooLong))
        try await writing.value
        await transport.disconnect()
    }

    @Test("A custom limit bounds an unterminated message across reads")
    func customMessageOverLimit() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let limit = 1024
        let transport = StdioTransport(input: input, output: output, maximumMessageLength: limit, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        // One byte over the limit and no newline: the limit holds before a message ends.
        let bytes = Data(repeating: UInt8(ascii: "a"), count: limit + 1)
        let writing = Task {
            for offset in stride(from: 0, to: bytes.count, by: 256) {
                let end = min(offset + 256, bytes.count)
                try await Self.write(Data(bytes[offset..<end]), to: writer)
                #expect(await eventually { await transport.receivedByteCount >= end })
            }
        }

        // Before the fix the transport kept reading into its buffer and the stream stayed open.
        let result = await outcome(within: .seconds(120)) {
            for try await _ in stream {}
        }
        #expect(result.mcpError == .internalError(StdioTransport.messageTooLong(limit: limit)))
        try await writing.value
        #expect(await transport.receiveBufferSpan <= limit + 65536)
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
            await outcome(within: .seconds(120)) {
                for try await _ in stream { await delivered.increment() }
            }
        }

        // The transport has read one byte less than the limit; the next read ends the message
        // one byte past it and carries the next message, which must not be delivered.
        let limit = StdioTransport.maxMessageLength
        try await Self.write(Data(repeating: UInt8(ascii: "a"), count: limit - 1), to: writer)
        #expect(await eventually(within: .seconds(120)) { await transport.receiveBufferSpan == limit - 1 })
        try await Self.write(
            Data(("aa\n" + #"{"jsonrpc":"2.0","method":"ping","id":1}"# + "\n").utf8), to: writer)

        let result = await receiving.value
        let deliveredCount = await delivered.value
        #expect(result.mcpError == .internalError(StdioTransport.messageTooLong))
        #expect(deliveredCount == 0)
        await transport.disconnect()
    }

    @Test("A terminated custom oversize frame discards following messages")
    func terminatedCustomOversizeDiscardsFollowing() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, maximumMessageLength: 1024)
        try await transport.connect()
        let stream = await transport.receive()
        let bytes = Data((String(repeating: "a", count: 1025) + "\n"
            + #"{"jsonrpc":"2.0","method":"ping","id":1}"# + "\n").utf8)
        try await Self.write(bytes, to: writer)
        var delivered = 0
        await #expect(throws: MCPError.internalError(StdioTransport.messageTooLong(limit: 1024))) {
            for try await _ in stream { delivered += 1 }
        }
        #expect(delivered == 0)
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

    @Test("Custom and raised limits deliver exact-boundary messages", arguments: [1024, 20 << 20, Int.max])
    func customMessageAtLimit(limit: Int) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, maximumMessageLength: limit, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        var iterator = stream.makeAsyncIterator()

        let message = Data(repeating: UInt8(ascii: "a"), count: limit == .max ? 17 << 20 : limit)
        let writing = Task { try await Self.write(message + Data("\n".utf8), to: writer) }

        let received = try await iterator.next()
        try await writing.value
        #expect(received == message)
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

    // MARK: - Readiness

    @Test("A read waits without polling")
    func testIdleReadDoesNotPoll() async throws {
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
        var messages = stream.makeAsyncIterator()

        try writer.writeAll(Data("{\"a\":1}\n".utf8))
        #expect(try await messages.next() == Data("{\"a\":1}".utf8))
        // One read for one message: nothing reads again until the input is readable.
        #expect(await transport.readCount == 1)
        let searched = await transport.searchedByteCount

        // A loop that retried every 10 ms, as before, reads dozens of times in this window.
        let woke = await eventually(within: .milliseconds(500)) {
            let reads = await transport.readCount
            let searchedNow = await transport.searchedByteCount
            return reads != 1 || searchedNow != searched
        }
        #expect(!woke, "An idle transport read again")
        await transport.disconnect()
    }

    @Test("A cancelled send still writes when the output has room", arguments: DescriptorMode.allCases)
    func testCancelledSendWithRoomWrites(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        mode.apply(to: output)
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        let send = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await transport.send(Data("{}".utf8))
        }
        let result = await outcome(within: .seconds(30)) { try await send.value }
        #expect(!result.didTimeOut)
        #expect(result.error == nil)
        #expect(try await Self.read(reader, upTo: 3) == Data("{}\n".utf8))
        await transport.disconnect()
    }

    @Test("A 16 MiB send through a pipe completes", arguments: DescriptorMode.allCases)
    func testLargeSendCompletes(mode: DescriptorMode) async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? writer.close()
            try? reader.close()
            try? output.close()
        }
        mode.apply(to: output)
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()

        let message = Data(repeating: UInt8(ascii: "a"), count: StdioTransport.maxMessageLength)
        let received = Task { try await Self.read(reader, upTo: message.count + 1) }
        // In blocking mode the transport writes at most `PIPE_BUF` bytes per readiness event:
        // 32768 writes on Darwin.
        let sent = await outcome(within: .seconds(120)) { try await transport.send(message) }
        #expect(!sent.didTimeOut)
        #expect(sent.error == nil)
        let data = try await received.value
        #expect(data.count == message.count + 1)
        #expect(data == message + Data("\n".utf8))
        await transport.disconnect()
    }

    @Test("A send to a blocking output with room writes every chunk without waiting")
    func testSendWithRoomDoesNotWait() async throws {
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

        // 8 KiB fits an empty pipe on Darwin and Linux, in 16 chunks of `PIPE_BUF` on Darwin.
        let message = Data(repeating: UInt8(ascii: "a"), count: 8 * 1024 - 1)
        try #require(message.count > StdioTransport.blockingWriteLength)
        try await transport.send(message)
        // Each wait hops off the actor; a `poll` that finds room needs none.
        #expect(await transport.sendWaitCount == 0)
        #expect(try await Self.read(reader, upTo: message.count + 1) == message + Data("\n".utf8))
        await transport.disconnect()
    }

    @Test("A regular file is read to its end as input, and written as output")
    func testRegularFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
        let inputURL = directory.appendingPathComponent("stdio-input-\(UUID().uuidString)")
        let outputURL = directory.appendingPathComponent("stdio-output-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: inputURL)
            try? FileManager.default.removeItem(at: outputURL)
        }
        try Self.framed(Self.framingMessages).write(to: inputURL)
        let input = try FileDescriptor.open(inputURL.path, .readOnly)
        let output = try FileDescriptor.open(
            outputURL.path, .writeOnly, options: [.create, .truncate], permissions: .ownerReadWrite)
        defer {
            try? input.close()
            try? output.close()
        }

        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
        // kqueue never reports a regular file at its end readable, and epoll refuses regular
        // files: the transport reads them without waiting, to the end of the file.
        let received = await outcome(within: .seconds(30)) {
            var messages: [Data] = []
            for try await message in stream { messages.append(message) }
            return messages
        }
        guard case .returned(let messages) = received else {
            Issue.record("Expected the stream to finish at the end of the file, got \(received)")
            return
        }
        #expect(messages == Self.framingMessages)

        let sent = await outcome(within: .seconds(30)) { try await transport.send(Data("{}".utf8)) }
        #expect(!sent.didTimeOut)
        #expect(sent.error == nil)
        await transport.disconnect()
        #expect(try Data(contentsOf: outputURL) == Data("{}\n".utf8))
    }

    @Test("/dev/null as input ends the stream, and as output takes every send")
    func testDevNull() async throws {
        let input = try FileDescriptor.open("/dev/null", .readOnly)
        let output = try FileDescriptor.open("/dev/null", .writeOnly)
        defer {
            try? input.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        // epoll refuses /dev/null, so a dispatch source on it never fires on Linux.
        let received = await outcome(within: .seconds(30)) { for try await _ in stream {} }
        #expect(!received.didTimeOut)
        #expect(received.error == nil)
        let sent = await outcome(within: .seconds(30)) {
            try await transport.send(Data(repeating: UInt8(ascii: "a"), count: 1 << 20))
        }
        #expect(!sent.didTimeOut)
        #expect(sent.error == nil)
        await transport.disconnect()
    }

    // MARK: - End of input and read errors

    /// The messages a stream delivered, kept when the stream then fails.
    private actor Delivered {
        private(set) var messages: [Data] = []
        func append(_ message: Data) { messages.append(message) }
    }

    /// Collects the stream's messages until it finishes, and how it finished.
    private static func collect(
        _ stream: AsyncThrowingStream<Data, Swift.Error>
    ) async -> (messages: [Data], outcome: Outcome<Void>) {
        let delivered = Delivered()
        let outcome = await outcome(within: .seconds(30)) {
            for try await message in stream { await delivered.append(message) }
        }
        return (await delivered.messages, outcome)
    }

    /// The `Errno` a stream that finished by throwing `transportError` carries.
    private static func transportErrno(_ outcome: Outcome<Void>) -> Errno? {
        guard case .transportError(let error) = outcome.mcpError else { return nil }
        return error as? Errno
    }

    @Test("The end of the input finishes the stream without an error")
    func testEndOfInputFinishesNormally() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        try writer.writeAll(Data("{\"a\":1}\n".utf8))
        try writer.close()
        let (messages, outcome) = await Self.collect(stream)
        #expect(!outcome.didTimeOut)
        #expect(outcome.error == nil)
        #expect(messages == [Data("{\"a\":1}".utf8)])
        await transport.disconnect()
    }

    @Test("A failed read finishes the stream with transportError and its errno; sends still work")
    func testFailedReadFinishesWithError() async throws {
        // A read from a directory fails with EISDIR on Darwin and Linux.
        let input = try FileDescriptor.open(FileManager.default.temporaryDirectory.path, .readOnly)
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? input.close()
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        let (messages, outcome) = await Self.collect(stream)
        #expect(!outcome.didTimeOut)
        // Before the fix the stream finished as if the input had ended.
        #expect(Self.transportErrno(outcome) == .isDirectory, "Got \(outcome)")
        #expect(messages.isEmpty)

        // The output is a descriptor of its own: sends go on until disconnect().
        try await transport.send(Data("{}".utf8))
        #expect(try await Self.read(reader, upTo: 3) == Data("{}\n".utf8))
        await transport.disconnect()
        await transport.disconnect()
        await #expect(throws: MCPError.connectionClosed) { try await transport.send(Data("{}".utf8)) }
    }

    @Test("A reset socket finishes the stream with ECONNRESET after the messages before it")
    func testResetSocketFinishesWithError() async throws {
        let (input, peer) = try LoopbackTCP.connectedPair()
        var peerClosed = false
        defer {
            _ = close(input)
            if !peerClosed { _ = close(peer) }
        }
        let (reader, output) = try FileDescriptor.pipe()
        defer {
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: FileDescriptor(rawValue: input), output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        try FileDescriptor(rawValue: peer).writeAll(Data("{\"a\":1}\n".utf8))
        // Reset only once the message is read: a reset drops what the socket still holds.
        #expect(await eventually { await transport.receivedByteCount == 8 })
        peerClosed = true
        LoopbackTCP.reset(peer)

        let (messages, outcome) = await Self.collect(stream)
        #expect(!outcome.didTimeOut)
        #expect(Self.transportErrno(outcome) == .connectionReset, "Got \(outcome)")
        #expect(messages == [Data("{\"a\":1}".utf8)])
        await transport.disconnect()
    }

    @Test("DescriptorReadiness.wait(afterWouldBlock: true) observes cancellation even when poll reports ready")
    func testDescriptorReadinessAfterWouldBlockChecksCancellation() async throws {
        let (reader, writer) = try FileDescriptor.pipe()
        defer {
            try? reader.close()
            try? writer.close()
        }
        let queue = DispatchQueue(label: "mcp.test.readiness")
        let writable = try DescriptorReadiness(writer, for: .write, queue: queue)
        #expect(writable.isReadyNow())

        // Without afterWouldBlock, a ready descriptor returns even if the task is cancelled.
        let readyTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writable.wait(cancellable: true)
        }
        try await readyTask.value

        // After EAGAIN (afterWouldBlock: true), cancellation is checked instead of returning
        // immediately on poll readiness.
        let afterWouldBlockTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writable.wait(cancellable: true, afterWouldBlock: true)
        }
        await #expect(throws: CancellationError.self) {
            try await afterWouldBlockTask.value
        }

        await writable.close()
    }

    @Test("DescriptorReadiness treats a closed descriptor (POLLNVAL) as ready instead of hanging")
    func testDescriptorReadinessClosedDescriptorDoesNotHang() async throws {
        let (reader, writer) = try FileDescriptor.pipe()
        defer {
            try? reader.close()
            try? writer.close()
        }
        // Duplicate onto a high descriptor number (well above what parallel tests open)
        // so closing it cannot collide with a low descriptor allocated by another test.
        let highFD = try #require(
            [Int32(4096), 512, 128].lazy
                .map { fcntl(reader.rawValue, F_DUPFD, $0) }
                .first(where: { $0 >= 0 })
        )
        var highClosed = false
        defer {
            if !highClosed { _ = close(highFD) }
        }
        let queue = DispatchQueue(label: "mcp.test.readiness.pollnval")
        let readable = try DescriptorReadiness(FileDescriptor(rawValue: highFD), for: .read, queue: queue)
        #expect(!readable.isReadyNow())

        highClosed = true
        _ = close(highFD)

        // Before the fix, POLLNVAL caused readinessNow() to return nil, so isReadyNow()
        // returned false and wait(cancellable: false) hung forever waiting for the source.
        #expect(readable.isReadyNow())
        let waited = await outcome(within: .seconds(5)) {
            try await readable.wait(cancellable: false)
        }
        #expect(!waited.didTimeOut)
        #expect(waited.error == nil)

        await readable.close()
    }

    // Glibc's module doesn't export `posix_openpt`, `grantpt`, `unlockpt` and `ptsname`
    // (they need `_XOPEN_SOURCE`), and the watchOS and tvOS simulators may refuse /dev/ptmx,
    // so the test opens a pseudo-terminal on macOS and iOS (checked on the simulator) only.
    #if os(macOS) || os(iOS)
        @Test("A terminal as input is read when a line arrives, while sends go on")
        func testTerminalInput() async throws {
            let primary = posix_openpt(O_RDWR | O_NOCTTY)
            try #require(primary >= 0)
            defer { _ = close(primary) }
            try #require(grantpt(primary) == 0 && unlockpt(primary) == 0)
            let path = try #require(ptsname(primary).map { String(cString: $0) })
            let terminalDescriptor = open(path, O_RDONLY | O_NOCTTY)
            try #require(terminalDescriptor >= 0)
            let terminal = FileDescriptor(rawValue: terminalDescriptor)
            let (reader, output) = try FileDescriptor.pipe()
            defer {
                try? terminal.close()
                try? reader.close()
                try? output.close()
            }

            let transport = StdioTransport(input: terminal, output: output, logger: nil)
            try await transport.connect()
            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var messages = stream.makeAsyncIterator()

            // No line is typed yet: a read that blocked the actor would hold this send back.
            let sent = await outcome(within: .seconds(30)) { try await transport.send(Data("{}".utf8)) }
            #expect(!sent.didTimeOut)
            #expect(try await Self.read(reader, upTo: 3) == Data("{}\n".utf8))

            try FileDescriptor(rawValue: primary).writeAll(Data("{\"a\":1}\n".utf8))
            #expect(try await messages.next() == Data("{\"a\":1}".utf8))
            await transport.disconnect()
        }
    #endif

    // MARK: - Framing

    /// Messages for the framing tests: an object, a batch, an escaped newline in a string,
    /// and the four bytes of U+1F493, which start a 0.12 `NetworkTransport` heartbeat.
    static let framingMessages = [
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#,
        #"{"jsonrpc":"2.0","id":3,"result":{"text":"two\nlines"}}"#,
        "{\"jsonrpc\":\"2.0\",\"method\":\"note\",\"params\":{\"text\":\"\u{1F493}\"}}",
    ].map { Data($0.utf8) }

    /// `messages`, each followed by a newline.
    static func framed(_ messages: [Data]) -> Data {
        messages.reduce(into: Data()) { $0 += $1 + Data("\n".utf8) }
    }

    @Test("Messages arrive intact when a read ends at any byte")
    func testReadEndingAtEveryByte() async throws {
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
        var messages = stream.makeAsyncIterator()

        let bytes = Self.framed(Self.framingMessages)
        for split in 1..<bytes.count {
            // The transport reads the first part before the rest is written.
            let before = await transport.receivedByteCount
            try writer.writeAll(bytes[..<split])
            #expect(await eventually { await transport.receivedByteCount == before + split })
            try writer.writeAll(bytes[split...])
            for expected in Self.framingMessages {
                #expect(try await messages.next() == expected, "Split at byte \(split)")
            }
        }
        await transport.disconnect()
    }

    @Test("Messages arrive intact when each read gets one byte")
    func testOneBytePerRead() async throws {
        let (input, writer) = try FileDescriptor.pipe()
        let (reader, output) = try FileDescriptor.pipe()
        var writerClosed = false
        defer {
            try? input.close()
            if !writerClosed { try? writer.close() }
            try? reader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()

        let bytes = Self.framed(Self.framingMessages)
        for (index, byte) in bytes.enumerated() {
            try writer.writeAll([byte])
            #expect(await eventually { await transport.receivedByteCount == index + 1 })
        }
        #expect(await transport.readCount == bytes.count)
        writerClosed = true
        try writer.close()

        let received = await outcome(within: .seconds(30)) {
            var messages: [Data] = []
            for try await message in stream { messages.append(message) }
            return messages
        }
        guard case .returned(let messages) = received else {
            Issue.record("Expected the stream to finish at the end of the input, got \(received)")
            return
        }
        #expect(messages == Self.framingMessages)
        await transport.disconnect()
    }

    @Test("Several messages in one read arrive intact and in order")
    func testSeveralMessagesPerRead() async throws {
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
        var messages = stream.makeAsyncIterator()

        // A pipe write of at most `PIPE_BUF` bytes (512 on Darwin) arrives whole, so one read
        // gets every message.
        let bytes = Self.framed(Self.framingMessages)
        try #require(bytes.count <= Int(PIPE_BUF))
        try writer.writeAll(bytes)
        for expected in Self.framingMessages {
            #expect(try await messages.next() == expected)
        }
        #expect(await transport.readCount == 1)
        await transport.disconnect()
    }

    // MARK: - Cancellation and Unwatched EAGAIN Handling

    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test(
            "Pre-cancelled large send throws CancellationError without partial write or hang",
            .timeLimit(.minutes(2)),
            arguments: DescriptorMode.allCases)
        func testPreCancelledLargeSendThrowsWithoutPartialWrite(mode: DescriptorMode) async throws {
            let (input, writer) = try FileDescriptor.pipe()
            let (reader, output) = try FileDescriptor.pipe()
            defer {
                try? input.close()
                try? writer.close()
                try? reader.close()
                try? output.close()
            }
            mode.apply(to: output)

            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            do {
                // Larger than both PIPE_BUF and typical pipe capacity; nothing reads from `reader`.
                let largePayload = Data(repeating: UInt8(ascii: "x"), count: 1 << 20)
                let cancelledSend = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await transport.send(largePayload)
                }

                let result = await outcome(within: .seconds(30)) { try await cancelledSend.value }
                #expect(!result.didTimeOut, "Pre-cancelled large send hung (\(mode.testDescription))")
                #expect(result.error is CancellationError)

                // Verify zero partial bytes were written by sending a clean small message next.
                let followUp = Data(#"{"ok":true}"#.utf8)
                try await transport.send(followUp)
                let received = try await Self.read(reader, upTo: followUp.count + 1)
                #expect(received == followUp + Data("\n".utf8))
            } catch {
                await transport.disconnect()
                throw error
            }

            await transport.disconnect()
        }

        @Test(
            "Pre-cancelled small send on a non-ready output throws CancellationError",
            .timeLimit(.minutes(2)),
            arguments: DescriptorMode.allCases)
        func testPreCancelledSmallSendOnNonReadyOutputThrows(mode: DescriptorMode) async throws {
            let (input, writer) = try FileDescriptor.pipe()
            let (reader, output) = try FileDescriptor.pipe()
            var outputClosed = false
            defer {
                try? input.close()
                try? writer.close()
                try? reader.close()
                if !outputClosed { try? output.close() }
            }

            // Fill the output pipe completely in non-blocking mode so `isReadyNow()` is false.
            DescriptorMode.nonBlocking.apply(to: output)
            var filledBytes = 0
            for chunkSize in [4096, 64, 1] {
                let chunk = [UInt8](repeating: UInt8(ascii: "f"), count: chunkSize)
                while true {
                    do {
                        let written = try chunk.withUnsafeBytes { try output.write($0) }
                        if written == 0 { break }
                        filledBytes += written
                    } catch let error as Errno where error == .resourceTemporarilyUnavailable {
                        break
                    }
                }
            }
            mode.apply(to: output)

            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()

            // Small payload (well under PIPE_BUF), but the pipe has no room.
            let smallPayload = Data(#"{"ok":true}"#.utf8)
            #expect(smallPayload.count + 1 <= StdioTransport.blockingWriteLength)
            let cancelledSend = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await transport.send(smallPayload)
            }

            let result = await outcome(within: .seconds(30)) { try await cancelledSend.value }
            #expect(!result.didTimeOut, "Pre-cancelled small send hung (\(mode.testDescription))")
            #expect(result.error is CancellationError)
            #expect(await transport.sendWaitCount == 0)

            // Drain the pipe and verify only the filler bytes were present (nothing from the cancelled send).
            await transport.disconnect()
            outputClosed = true
            try output.close()
            let drained = try await Self.read(reader)
            #expect(drained.count == filledBytes)
        }

        @Test("DescriptorReadiness unwatched wait(afterWouldBlock: true) honors cancellation and close", .timeLimit(.minutes(2)))
        func testUnwatchedReadinessAfterWouldBlock() async throws {
            let devNull = try FileDescriptor.open("/dev/null", .writeOnly)
            defer { try? devNull.close() }
            let queue = DispatchQueue(label: "mcp.test.unwatched")
            let readiness = try DescriptorReadiness(devNull, for: .write, queue: queue)
            #expect(!readiness.waitsForReadiness)

            // Pre-cancelled cancellable wait after EAGAIN observes cancellation immediately.
            let cancelledTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await readiness.wait(cancellable: true, afterWouldBlock: true)
            }
            await #expect(throws: CancellationError.self) {
                try await cancelledTask.value
            }

            // Cancellation during an in-flight cancellable wait loop interrupts promptly with CancellationError.
            let enteredInFlight = Flag()
            let inFlightTask = Task {
                await enteredInFlight.set()
                while true {
                    try await readiness.wait(cancellable: true, afterWouldBlock: true)
                }
            }
            #expect(await eventually { await enteredInFlight.isSet })
            inFlightTask.cancel()
            let inFlightOutcome = await outcome(within: .seconds(30)) { try await inFlightTask.value }
            #expect(!inFlightOutcome.didTimeOut)
            #expect(inFlightOutcome.error is CancellationError)

            // Non-cancellable wait after EAGAIN completes after brief pacing even when task is cancelled.
            let uncancellableTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await readiness.wait(cancellable: false, afterWouldBlock: true)
            }
            let waitOutcome = await outcome(within: .seconds(30)) { try await uncancellableTask.value }
            #expect(!waitOutcome.didTimeOut)
            #expect(waitOutcome.error == nil)

            // close() interrupts an active unwatched retry loop without starving the actor running it.
            actor UnwatchedRetryActor {
                let readiness: DescriptorReadiness
                private(set) var iterations = 0

                init(readiness: DescriptorReadiness) {
                    self.readiness = readiness
                }

                func runRetryLoop() async throws {
                    while true {
                        iterations += 1
                        try await readiness.wait(cancellable: false, afterWouldBlock: true)
                    }
                }

                func ping() -> Bool { true }
            }

            let retryActor = UnwatchedRetryActor(readiness: readiness)
            let retryLoopTask = Task { try await retryActor.runRetryLoop() }
            // Observing iterations >= 1 and ping() proves the retry loop yields the actor.
            #expect(await eventually { await retryActor.iterations >= 1 })
            #expect(await retryActor.ping())

            await readiness.close()
            let retryLoopOutcome = await outcome(within: .seconds(30)) { try await retryLoopTask.value }
            #expect(!retryLoopOutcome.didTimeOut)
            #expect(retryLoopOutcome.mcpError == .connectionClosed)

            await #expect(throws: MCPError.connectionClosed) {
                try await readiness.wait(cancellable: true, afterWouldBlock: true)
            }
        }
    #endif
}
