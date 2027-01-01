import Dispatch
import Foundation
import Logging
import Testing

#if canImport(Darwin)
    import Darwin.POSIX
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(WinSDK)
    import WinSDK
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
        let (input, inputWriter) = try CloseOnExec.makePipe()
        let (outputReader, output) = try CloseOnExec.makePipe()
        defer {
            try? input.close()
            try? inputWriter.close()
            try? outputReader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        try await transport.connect()
        await transport.disconnect()
    }

    /// Whether a descriptor a test hands the transport is blocking, as a pipe is when created,
    /// or non-blocking, as a parent process may leave it.
    enum DescriptorMode: CaseIterable, Sendable, CustomTestStringConvertible {
        case blocking
        case nonBlocking

        #if os(Windows)
            /// `O_NONBLOCK` is POSIX.
            static var allCases: [DescriptorMode] { [.blocking] }
        #endif

        var testDescription: String { self == .blocking ? "blocking" : "non-blocking" }

        func apply(to descriptors: FileDescriptor...) {
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                for descriptor in descriptors {
                    let flags = fcntl(descriptor.rawValue, F_GETFL)
                    let mode = self == .blocking ? flags & ~O_NONBLOCK : flags | O_NONBLOCK
                    #expect(fcntl(descriptor.rawValue, F_SETFL, mode) == 0)
                }
            #endif
        }
    }

    // Descriptor status flags are POSIX.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        /// The status flags of `descriptor` that `F_SETFL` changes. Darwin also reports a flag of
        /// its own once a descriptor was written to (`FWASWRITTEN`), which no program sets.
        private static func statusFlags(_ descriptor: Int32) -> CInt {
            fcntl(descriptor, F_GETFL) & (O_NONBLOCK | O_APPEND)
        }

        @Test(
            "connect() and disconnect() leave the descriptors' flags unchanged",
            arguments: DescriptorMode.allCases)
        func testFlagsUnchanged(mode: DescriptorMode) async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    @Test("Disconnect releases a send waiting for room in the output", arguments: DescriptorMode.allCases)
    func testDisconnectDuringBackpressuredSend(mode: DescriptorMode) async throws {
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        #if os(Windows)
            // The read loop waits in a ReadFile call, which disconnect() cancels.
            #expect(await transport.receivedByteCount == 0)
        #else
            #expect(await transport.readCount == 0)
        #endif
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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

    // It fills the output until a write fails with EAGAIN, which only POSIX has.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test(
            "A send cancelled before it writes anything leaves the output to the next send",
            arguments: DescriptorMode.allCases)
        func testSendCancelledBeforeWriting(mode: DescriptorMode) async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    @Test("Disconnect ends a cancelled send that is finishing its message")
    func testDisconnectEndsCancelledSendMidFrame() async throws {
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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

    // Unix domain sockets are POSIX.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("Connect and disconnect over a socket pair")
        func testSocketPair() async throws {
            // Node.js gives a child process socket pairs, not pipes, as stdin and stdout;
            // on Darwin their st_dev is negative.
            let (input0, input1) = try CloseOnExec.makeUnixSocketPair()
            let (output0, output1) = try CloseOnExec.makeUnixSocketPair()
            defer { for fd in [input0, input1, output0, output1] { _ = close(fd) } }
            let inputFlags = Self.statusFlags(input0)
            let outputFlags = Self.statusFlags(output0)

            let transport = StdioTransport(
                input: FileDescriptor(rawValue: input0), output: FileDescriptor(rawValue: output0),
                logger: nil)
            try await transport.connect()
            let received: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var messages = received.makeAsyncIterator()
            try FileDescriptor(rawValue: input1).writeAll(Data("{\"a\":1}\n".utf8))
            #expect(try await messages.next() == Data("{\"a\":1}".utf8))
            try await transport.send(Data("{}".utf8))
            #expect(try await Self.read(FileDescriptor(rawValue: output1), upTo: 3) == Data("{}\n".utf8))
            await transport.disconnect()
            #expect(Self.statusFlags(input0) == inputFlags)
            #expect(Self.statusFlags(output0) == outputFlags)
        }
    #endif

    @Test("Send Message")
    func testStdioTransportSendMessage() async throws {
        let (reader, output) = try CloseOnExec.makePipe()
        let (input, inputWriter) = try CloseOnExec.makePipe()
        defer {
            try? reader.close()
            try? output.close()
            try? input.close()
            try? inputWriter.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        do {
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
        } catch {
            await transport.disconnect()
            throw error
        }

        await transport.disconnect()
    }

    @Test("Receive Message")
    func testStdioTransportReceiveMessage() async throws {
        let (input, writer) = try CloseOnExec.makePipe()
        let (outputReader, output) = try CloseOnExec.makePipe()
        var writerOpen = true
        defer {
            try? input.close()
            if writerOpen { try? writer.close() }
            try? outputReader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        do {
            try await transport.connect()

            // Write test message to input pipe
            let message = ["key": "value"]
            let messageData = try JSONEncoder().encode(message) + "\n".data(using: .utf8)!
            try writer.writeAll(messageData)
            writerOpen = false
            try writer.close()

            // Start receiving messages
            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            // Get first message
            let received = try await iterator.next()
            #expect(received == #"{"key":"value"}"#.data(using: .utf8)!)
        } catch {
            await transport.disconnect()
            throw error
        }

        await transport.disconnect()
    }

    // It checks the POSIX read buffer's compaction.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("Read buffer releases parsed messages")
        func testReadBufferStaysBounded() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    /// Writes `bytes` to `writer` off the cooperative pool. The write end is made non-blocking, so
    /// a reader that stops early makes this throw after `idleLimit` without progress (or `totalLimit`
    /// overall) instead of blocking forever.
    private static func write(
        _ bytes: Data, to writer: FileDescriptor,
        idleLimit: Duration = .seconds(30), totalLimit: Duration = .seconds(120)
    ) async throws {
        try await offThreadPool {
            #if os(Windows)
                // A pipe is blocking on Windows by default: the write waits until the reader has
                // taken every byte, and a reader that stops early leaves it to the test's
                // time limit.
                _ = try writer.writeAll(bytes)
            #else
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
            #endif
        }
    }

    // It checks the POSIX read loop's newline search.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("A message read in many pieces is searched for its newline once")
        func testLongMessageIsSearchedOnce() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    @Test("A message longer than 16 MiB ends the receive stream")
    func testMessageOverLimitEndsStream() async throws {
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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

    // It checks the POSIX read buffer's span.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("A custom limit bounds an unterminated message across reads")
        func customMessageOverLimit() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    // It checks the POSIX read buffer's span.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("A message that ends past 16 MiB in the read that completes it ends the receive stream")
        func testCompletedMessageOverLimitEndsStream() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    @Test("A terminated custom oversize frame discards following messages")
    func terminatedCustomOversizeDiscardsFollowing() async throws {
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (outputReader, output) = try CloseOnExec.makePipe()
        var writerOpen = true
        defer {
            try? input.close()
            if writerOpen { try? writer.close() }
            try? outputReader.close()
            try? output.close()
        }
        let transport = StdioTransport(input: input, output: output, logger: nil)
        do {
            try await transport.connect()

            // Write invalid JSON to input pipe
            let invalidJSON = #"{ invalid json }"#
            try writer.writeAll(invalidJSON.data(using: .utf8)!)
            writerOpen = false
            try writer.close()

            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var iterator = stream.makeAsyncIterator()

            _ = try await iterator.next()
        } catch {
            await transport.disconnect()
            throw error
        }

        await transport.disconnect()
    }

    @Test("Send Error")
    func testStdioTransportSendError() async throws {
        let (input, inputWriter) = try CloseOnExec.makePipe()
        defer {
            try? input.close()
            try? inputWriter.close()
        }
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
        let (outputReader, output) = try CloseOnExec.makePipe()
        defer {
            try? outputReader.close()
            try? output.close()
        }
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

    // It checks the POSIX readiness wait.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("A read waits without polling")
        func testIdleReadDoesNotPoll() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    @Test("A cancelled send still writes when the output has room", arguments: DescriptorMode.allCases)
    func testCancelledSendWithRoomWrites(mode: DescriptorMode) async throws {
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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

    // It checks the POSIX writes of at most PIPE_BUF bytes.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("A send to a blocking output with room writes every chunk without waiting")
        func testSendWithRoomDoesNotWait() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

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
        let input = try FileDescriptor.open(FilePath(inputURL.path), .readOnly, options: .closeOnExec)
        let output = try FileDescriptor.open(
            FilePath(outputURL.path), .writeOnly, options: [.create, .truncate, .closeOnExec],
            permissions: .ownerReadWrite)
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
        #if os(Windows)
            let null: FilePath = "NUL"
        #else
            let null: FilePath = "/dev/null"
        #endif
        let input = try FileDescriptor.open(null, .readOnly, options: .closeOnExec)
        let output = try FileDescriptor.open(null, .writeOnly, options: .closeOnExec)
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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

    // Windows can't open a directory as a file to read from.
    #if !os(Windows)
        @Test("A failed read finishes the stream with transportError and its errno; sends still work")
        func testFailedReadFinishesWithError() async throws {
            // A read from a directory fails with EISDIR on Darwin and Linux.
            let input = try FileDescriptor.open(
                FileManager.default.temporaryDirectory.path, .readOnly, options: .closeOnExec)
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    // LoopbackTCP uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("A reset socket finishes the stream with ECONNRESET after the messages before it")
        func testResetSocketFinishesWithError() async throws {
            let (input, peer) = try LoopbackTCP.connectedPair()
            var peerClosed = false
            defer {
                _ = close(input)
                if !peerClosed { _ = close(peer) }
            }
            let (reader, output) = try CloseOnExec.makePipe()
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
    #endif

    // DescriptorReadiness is POSIX.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("DescriptorReadiness.wait(afterWouldBlock: true) observes cancellation even when poll reports ready")
        func testDescriptorReadinessAfterWouldBlockChecksCancellation() async throws {
            let (reader, writer) = try CloseOnExec.makePipe()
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
    #endif

    // DescriptorReadiness is POSIX.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("DescriptorReadiness treats a closed descriptor (POLLNVAL) as ready instead of hanging")
        func testDescriptorReadinessClosedDescriptorDoesNotHang() async throws {
            let (reader, writer) = try CloseOnExec.makePipe()
            defer {
                try? reader.close()
                try? writer.close()
            }
            // Duplicate onto a high descriptor number (well above what parallel tests open)
            // so closing it cannot collide with a low descriptor allocated by another test.
            let highFD = try #require(
                [Int32(4096), 512, 128].lazy
                    .map { fcntl(reader.rawValue, F_DUPFD_CLOEXEC, $0) }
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
    #endif

    // Glibc's module doesn't export `posix_openpt`, `grantpt`, `unlockpt` and `ptsname`
    // (they need `_XOPEN_SOURCE`), and the watchOS and tvOS simulators may refuse /dev/ptmx,
    // so the test opens a pseudo-terminal on macOS and iOS (checked on the simulator) only.
    #if os(macOS) || os(iOS)
        /// Returns the replica device path of a pseudo-terminal primary descriptor using the
        /// thread-safe `ptsname_r` so concurrent tests in this suite do not race on `ptsname`'s
        /// shared static buffer.
        private static func replicaTerminalPath(for primary: Int32) throws -> String {
            var buffer = [CChar](repeating: 0, count: 128)
            try #require(ptsname_r(primary, &buffer, buffer.count) == 0)
            let bytes = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            return String(decoding: bytes, as: UTF8.self)
        }

        @Test("A terminal as input is read when a line arrives, while sends go on")
        func testTerminalInput() async throws {
            let primary = posix_openpt(O_RDWR | O_NOCTTY)
            try #require(primary >= 0)
            CloseOnExec.mark(primary)
            defer { _ = close(primary) }
            try #require(grantpt(primary) == 0 && unlockpt(primary) == 0)
            let path = try Self.replicaTerminalPath(for: primary)
            let terminalDescriptor = open(path, O_RDONLY | O_NOCTTY | O_CLOEXEC)
            try #require(terminalDescriptor >= 0)
            let terminal = FileDescriptor(rawValue: terminalDescriptor)
            let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        let (input, writer) = try CloseOnExec.makePipe()
        let (reader, output) = try CloseOnExec.makePipe()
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
        // gets every message. On Windows, a write that fits the pipe's buffer (64 KiB in
        // CloseOnExec.makePipe()) does.
        let bytes = Self.framed(Self.framingMessages)
        #if os(Windows)
            try #require(bytes.count <= 65536)
        #else
            try #require(bytes.count <= Int(PIPE_BUF))
        #endif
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
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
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
            let devNull = try FileDescriptor.open("/dev/null", .writeOnly, options: .closeOnExec)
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

        // MARK: - Broken Pipe (SIGPIPE / EPIPE)

        @Test(
            "Sending after the peer closes the pipe or socket throws EPIPE",
            arguments: DescriptorMode.allCases)
        func testSendAfterPeerClosesThrowsBrokenPipe(mode: DescriptorMode) async throws {
            let payloads = [
                Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8),
                Data(),
                Data(repeating: UInt8(ascii: "x"), count: StdioTransport.blockingWriteLength * 2),
            ]

            // Pipe
            do {
                let (input, writer) = try CloseOnExec.makePipe()
                let (reader, output) = try CloseOnExec.makePipe()
                defer {
                    try? input.close()
                    try? writer.close()
                    try? output.close()
                }
                mode.apply(to: output)
                let transport = StdioTransport(input: input, output: output, logger: nil)
                try await transport.connect()
                try reader.close()

                for payload in payloads {
                    let result = await outcome(within: .seconds(30)) {
                        try await transport.send(payload)
                    }
                    #expect(!result.didTimeOut)
                    #expect(Self.transportErrno(result) == .brokenPipe, "Got \(result)")
                }
                #expect(await transport.activeSends == 0)
                await transport.disconnect()
            }

            // Unix socket pair
            do {
                let (input0, input1) = try CloseOnExec.makeUnixSocketPair()
                let (output0, output1) = try CloseOnExec.makeUnixSocketPair()
                var outputPeerClosed = false
                defer {
                    _ = close(input0)
                    _ = close(input1)
                    _ = close(output0)
                    if !outputPeerClosed { _ = close(output1) }
                }
                mode.apply(to: FileDescriptor(rawValue: output0))
                let transport = StdioTransport(
                    input: FileDescriptor(rawValue: input0),
                    output: FileDescriptor(rawValue: output0),
                    logger: nil)
                try await transport.connect()
                outputPeerClosed = true
                _ = close(output1)

                for payload in payloads {
                    let result = await outcome(within: .seconds(30)) {
                        try await transport.send(payload)
                    }
                    #expect(!result.didTimeOut)
                    #expect(Self.transportErrno(result) == .brokenPipe, "Got \(result)")
                }
                #expect(await transport.activeSends == 0)
                await transport.disconnect()
            }
        }

        #if canImport(Darwin)
            @Test("Darwin enables F_SETNOSIGPIPE for pipes, sockets, and terminals without clobbering overlapping transports or unwatched descriptors")
            func testDarwinNoSigPipeFlagHandling() async throws {
                // Pipe: enabled on connect, stays enabled across disconnect so overlapping or
                // duplicated descriptors sharing the open file description stay protected.
                do {
                    let (inputA, writerA) = try CloseOnExec.makePipe()
                    let (inputB, writerB) = try CloseOnExec.makePipe()
                    let (reader, outputA) = try CloseOnExec.makePipe()
                    let outputB = try CloseOnExec.duplicate(outputA.rawValue)
                    defer {
                        try? inputA.close()
                        try? writerA.close()
                        try? inputB.close()
                        try? writerB.close()
                        try? reader.close()
                        try? outputA.close()
                        try? outputB.close()
                    }
                    #expect(fcntl(outputA.rawValue, F_GETNOSIGPIPE) == 0)

                    let transportA = StdioTransport(input: inputA, output: outputA, logger: nil)
                    let transportB = StdioTransport(input: inputB, output: outputB, logger: nil)
                    try await transportA.connect()
                    try await transportB.connect()
                    #expect(fcntl(outputA.rawValue, F_GETNOSIGPIPE) == 1)
                    #expect(fcntl(outputB.rawValue, F_GETNOSIGPIPE) == 1)

                    await transportA.disconnect()
                    #expect(fcntl(outputB.rawValue, F_GETNOSIGPIPE) == 1)

                    await transportB.disconnect()
                    #expect(fcntl(outputB.rawValue, F_GETNOSIGPIPE) == 1)
                }

                // Unix socket pair: enabled on connect and stays enabled on disconnect.
                do {
                    let (input0, input1) = try CloseOnExec.makeUnixSocketPair()
                    let (output0, output1) = try CloseOnExec.makeUnixSocketPair()
                    defer { for fd in [input0, input1, output0, output1] { _ = close(fd) } }

                    #expect(fcntl(output0, F_GETNOSIGPIPE) == 0)
                    let transport = StdioTransport(
                        input: FileDescriptor(rawValue: input0),
                        output: FileDescriptor(rawValue: output0),
                        logger: nil)
                    try await transport.connect()
                    #expect(fcntl(output0, F_GETNOSIGPIPE) == 1)

                    await transport.disconnect()
                    #expect(fcntl(output0, F_GETNOSIGPIPE) == 1)
                }

                // Terminal (pty): enabled on connect and stays enabled on disconnect.
                #if os(macOS) || os(iOS)
                    do {
                        let primary = posix_openpt(O_RDWR | O_NOCTTY)
                        try #require(primary >= 0)
                        CloseOnExec.mark(primary)
                        defer { _ = close(primary) }
                        try #require(grantpt(primary) == 0 && unlockpt(primary) == 0)
                        let path = try Self.replicaTerminalPath(for: primary)
                        let terminalDescriptor = open(path, O_WRONLY | O_NOCTTY | O_CLOEXEC)
                        try #require(terminalDescriptor >= 0)
                        let terminal = FileDescriptor(rawValue: terminalDescriptor)
                        let (input, writer) = try CloseOnExec.makePipe()
                        defer {
                            try? terminal.close()
                            try? input.close()
                            try? writer.close()
                        }

                        #expect(fcntl(terminal.rawValue, F_GETNOSIGPIPE) == 0)
                        let transport = StdioTransport(input: input, output: terminal, logger: nil)
                        try await transport.connect()
                        #expect(fcntl(terminal.rawValue, F_GETNOSIGPIPE) == 1)

                        await transport.disconnect()
                        #expect(fcntl(terminal.rawValue, F_GETNOSIGPIPE) == 1)
                    }
                #endif

                // Unwatched descriptor (/dev/null): F_SETNOSIGPIPE is not modified.
                do {
                    let input = try FileDescriptor.open("/dev/null", .readOnly, options: .closeOnExec)
                    let output = try FileDescriptor.open("/dev/null", .writeOnly, options: .closeOnExec)
                    defer {
                        try? input.close()
                        try? output.close()
                    }
                    #expect(fcntl(output.rawValue, F_GETNOSIGPIPE) == 0)
                    let transport = StdioTransport(input: input, output: output, logger: nil)
                    try await transport.connect()
                    #expect(fcntl(output.rawValue, F_GETNOSIGPIPE) == 0)
                    await transport.disconnect()
                }
            }
        #endif

        #if os(macOS) || os(Linux)
            /// Resets the process-wide `SIGPIPE` disposition to `SIG_DFL` and fails loudly if
            /// `SIGPIPE` is blocked on the calling thread at exit-test start.
            private static func requireDefaultUnblockedSIGPIPE() {
                _ = signal(SIGPIPE, SIG_DFL)
                var current = sigset_t()
                precondition(pthread_sigmask(SIG_SETMASK, nil, &current) == 0)
                precondition(
                    sigismember(&current, SIGPIPE) == 0,
                    "Exit test inherited SIGPIPE blocked on the calling thread")
            }

            @Test(
                "Sending to a closed pipe with SIGPIPE set to SIG_DFL throws EPIPE without terminating the process",
                .timeLimit(.minutes(2)))
            func testSendToClosedPipeDoesNotTerminateWithSIGPIPE() async {
                await #expect(processExitsWith: .success) {
                    StdioTransportTests.requireDefaultUnblockedSIGPIPE()
                    let (input, writer) = try CloseOnExec.makePipe()
                    let (reader, output) = try CloseOnExec.makePipe()
                    defer {
                        try? input.close()
                        try? writer.close()
                        try? output.close()
                    }
                    let transport = StdioTransport(input: input, output: output, logger: nil)
                    try await transport.connect()
                    try reader.close()

                    let payloads = [
                        Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8),
                        Data(),
                        Data(repeating: UInt8(ascii: "x"), count: StdioTransport.blockingWriteLength * 2),
                    ]
                    for payload in payloads {
                        do {
                            try await transport.send(payload)
                            preconditionFailure("Expected EPIPE on closed blocking pipe")
                        } catch MCPError.transportError(let underlying) {
                            precondition(
                                (underlying as? Errno) == .brokenPipe,
                                "Expected Errno.brokenPipe, got \(underlying)")
                        }
                    }

                    let flags = fcntl(output.rawValue, F_GETFL)
                    precondition(flags >= 0 && fcntl(output.rawValue, F_SETFL, flags | O_NONBLOCK) == 0)
                    do {
                        try await transport.send(Data("{}".utf8))
                        preconditionFailure("Expected EPIPE on closed non-blocking pipe")
                    } catch MCPError.transportError(let underlying) {
                        precondition(
                            (underlying as? Errno) == .brokenPipe,
                            "Expected Errno.brokenPipe, got \(underlying)")
                    }

                    #if canImport(Glibc) || canImport(Musl)
                        var pipeSet = sigset_t()
                        _ = sigemptyset(&pipeSet)
                        _ = sigaddset(&pipeSet, SIGPIPE)

                        // 1. Unblocked before call on this thread: mask is preserved for
                        //    if: false, normal return, non-EPIPE errors, and EPIPE failures.
                        var currentSet = sigset_t()
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(
                            sigismember(&currentSet, SIGPIPE) == 0,
                            "Expected SIGPIPE unblocked on this thread before synchronous helper checks")
                        _ = try StdioTransport.suppressingSIGPIPE(if: false) { _ in 1 }
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(sigismember(&currentSet, SIGPIPE) == 0)
                        _ = try StdioTransport.suppressingSIGPIPE(if: true) { _ in 1 }
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(sigismember(&currentSet, SIGPIPE) == 0)
                        do {
                            _ = try StdioTransport.suppressingSIGPIPE(if: true) { _ -> Int in
                                throw Errno.resourceTemporarilyUnavailable
                            }
                            preconditionFailure("Expected EAGAIN")
                        } catch let error as Errno where error == .resourceTemporarilyUnavailable {
                            // Expected.
                        }
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(sigismember(&currentSet, SIGPIPE) == 0)
                        do {
                            _ = try StdioTransport.suppressingSIGPIPE(if: true) { _ in
                                var byte = UInt8(ascii: "\n")
                                return try withUnsafeBytes(of: &byte) { try output.write($0) }
                            }
                            preconditionFailure("Expected EPIPE on closed pipe")
                        } catch let error as Errno where error == .brokenPipe {
                            // Expected.
                        }
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(sigismember(&currentSet, SIGPIPE) == 0)

                        // 2. Partial pipe write that returns normally with SIGPIPE pending:
                        //    signaling sawShortWrite drains the thread-pending SIGPIPE before
                        //    restoring the unblocked mask so the process does not terminate.
                        let partial = try StdioTransport.suppressingSIGPIPE(if: true) { sawShortWrite in
                            sawShortWrite = true
                            precondition(raise(SIGPIPE) == 0)
                            return 1
                        }
                        precondition(partial == 1)
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(sigismember(&currentSet, SIGPIPE) == 0)

                        // 3. Caller already blocked SIGPIPE (not pending): write drains the
                        //    SIGPIPE it caused and keeps SIGPIPE blocked until caller unblocks.
                        var oldSet = sigset_t()
                        precondition(pthread_sigmask(SIG_BLOCK, &pipeSet, &oldSet) == 0)
                        do {
                            _ = try StdioTransport.suppressingSIGPIPE(if: true) { _ in
                                var byte = UInt8(ascii: "\n")
                                return try withUnsafeBytes(of: &byte) { try output.write($0) }
                            }
                            preconditionFailure("Expected EPIPE on closed pipe with SIGPIPE pre-blocked")
                        } catch let error as Errno where error == .brokenPipe {
                            // Expected.
                        }
                        precondition(pthread_sigmask(SIG_SETMASK, nil, &currentSet) == 0)
                        precondition(sigismember(&currentSet, SIGPIPE) == 1)
                        precondition(pthread_sigmask(SIG_SETMASK, &oldSet, nil) == 0)

                        // 4. Caller already blocked SIGPIPE and had one pending: write preserves
                        //    the caller's pending SIGPIPE instead of draining it.
                        precondition(pthread_sigmask(SIG_BLOCK, &pipeSet, &oldSet) == 0)
                        precondition(raise(SIGPIPE) == 0)
                        do {
                            _ = try StdioTransport.suppressingSIGPIPE(if: true) { _ in
                                var byte = UInt8(ascii: "\n")
                                return try withUnsafeBytes(of: &byte) { try output.write($0) }
                            }
                            preconditionFailure("Expected EPIPE with pre-pending SIGPIPE")
                        } catch let error as Errno where error == .brokenPipe {
                            // Expected.
                        }
                        var pending = sigset_t()
                        precondition(sigpending(&pending) == 0)
                        precondition(sigismember(&pending, SIGPIPE) == 1)
                        var timeout = timespec()
                        while sigtimedwait(&pipeSet, nil, &timeout) < 0 && errno == EINTR {}
                        precondition(pthread_sigmask(SIG_SETMASK, &oldSet, nil) == 0)
                    #endif

                    let previousHandler = signal(SIGPIPE, SIG_DFL)
                    precondition(
                        previousHandler == nil,
                        "StdioTransport must not modify process-wide SIGPIPE disposition")

                    await transport.disconnect()
                }
            }

            @Test(
                "Disconnecting one transport on a duplicated output does not re-enable SIGPIPE for another",
                .timeLimit(.minutes(2)))
            func testOverlappingDisconnectDoesNotReEnableSIGPIPE() async {
                await #expect(processExitsWith: .success) {
                    StdioTransportTests.requireDefaultUnblockedSIGPIPE()
                    let (inputA, writerA) = try CloseOnExec.makePipe()
                    let (inputB, writerB) = try CloseOnExec.makePipe()
                    let (reader, outputA) = try CloseOnExec.makePipe()
                    let outputB = try CloseOnExec.duplicate(outputA.rawValue)
                    defer {
                        try? inputA.close()
                        try? writerA.close()
                        try? inputB.close()
                        try? writerB.close()
                        try? outputA.close()
                        try? outputB.close()
                    }

                    let transportA = StdioTransport(input: inputA, output: outputA, logger: nil)
                    let transportB = StdioTransport(input: inputB, output: outputB, logger: nil)
                    try await transportA.connect()
                    try await transportB.connect()
                    await transportA.disconnect()

                    try reader.close()
                    do {
                        try await transportB.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
                        preconditionFailure("Expected EPIPE on second transport after first disconnected")
                    } catch MCPError.transportError(let underlying) {
                        precondition(
                            (underlying as? Errno) == .brokenPipe,
                            "Expected Errno.brokenPipe, got \(underlying)")
                    }
                    await transportB.disconnect()
                }
            }

            @Test(
                "Sending to a closed socket pair with SIGPIPE set to SIG_DFL throws EPIPE without terminating the process",
                .timeLimit(.minutes(2)))
            func testSendToClosedSocketPairDoesNotTerminateWithSIGPIPE() async {
                await #expect(processExitsWith: .success) {
                    StdioTransportTests.requireDefaultUnblockedSIGPIPE()
                    let (input0, input1) = try CloseOnExec.makeUnixSocketPair()
                    let (output0, output1) = try CloseOnExec.makeUnixSocketPair()
                    var outputPeerClosed = false
                    defer {
                        _ = close(input0)
                        _ = close(input1)
                        _ = close(output0)
                        if !outputPeerClosed { _ = close(output1) }
                    }

                    let transport = StdioTransport(
                        input: FileDescriptor(rawValue: input0),
                        output: FileDescriptor(rawValue: output0),
                        logger: nil)
                    try await transport.connect()
                    outputPeerClosed = true
                    _ = close(output1)

                    let payloads = [
                        Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8),
                        Data(),
                        Data(repeating: UInt8(ascii: "x"), count: StdioTransport.blockingWriteLength * 2),
                    ]
                    for payload in payloads {
                        do {
                            try await transport.send(payload)
                            preconditionFailure("Expected EPIPE on closed socket pair")
                        } catch MCPError.transportError(let underlying) {
                            precondition(
                                (underlying as? Errno) == .brokenPipe,
                                "Expected Errno.brokenPipe, got \(underlying)")
                        }
                    }

                    let previousHandler = signal(SIGPIPE, SIG_DFL)
                    precondition(
                        previousHandler == nil,
                        "StdioTransport must not modify process-wide SIGPIPE disposition")

                    await transport.disconnect()
                }
            }

            @Test(
                "Sending to a socket pair closed before connect() throws EPIPE without terminating the process",
                .timeLimit(.minutes(2)))
            func testSendToPreClosedSocketPairDoesNotTerminateWithSIGPIPE() async {
                await #expect(processExitsWith: .success) {
                    StdioTransportTests.requireDefaultUnblockedSIGPIPE()
                    let (input0, input1) = try CloseOnExec.makeUnixSocketPair()
                    let (output0, output1) = try CloseOnExec.makeUnixSocketPair()
                    var inputPeerClosed = false
                    var outputPeerClosed = false
                    defer {
                        _ = close(input0)
                        if !inputPeerClosed { _ = close(input1) }
                        _ = close(output0)
                        if !outputPeerClosed { _ = close(output1) }
                    }

                    // Buffer an incoming message and close both peer ends BEFORE connect().
                    // On Darwin, F_SETNOSIGPIPE returns EINVAL on a pre-closed AF_UNIX socketpair,
                    // exercising the MSG_NOSIGNAL fallback while readLoop drains buffered input.
                    try FileDescriptor(rawValue: input1).writeAll(Data("{\"a\":1}\n".utf8))
                    inputPeerClosed = true
                    _ = close(input1)
                    outputPeerClosed = true
                    _ = close(output1)

                    let transport = StdioTransport(
                        input: FileDescriptor(rawValue: input0),
                        output: FileDescriptor(rawValue: output0),
                        logger: nil)
                    try await transport.connect()
                    #if canImport(Darwin)
                        let fallbackEnabled = await transport.usesSendNoSignal
                        precondition(
                            fallbackEnabled,
                            "Expected MSG_NOSIGNAL fallback after F_SETNOSIGPIPE failure on pre-closed socket pair")
                        precondition(
                            fcntl(output0, F_GETNOSIGPIPE) != 1,
                            "Expected F_GETNOSIGPIPE to remain disabled on pre-closed socket pair")
                    #endif

                    let streamIn = await transport.receive()
                    var messages = streamIn.makeAsyncIterator()
                    let buffered = try await messages.next()
                    precondition(buffered == Data("{\"a\":1}".utf8))

                    let payloads = [
                        Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8),
                        Data(),
                        Data(repeating: UInt8(ascii: "x"), count: StdioTransport.blockingWriteLength * 2),
                    ]
                    for payload in payloads {
                        do {
                            try await transport.send(payload)
                            preconditionFailure("Expected EPIPE on pre-closed blocking socket pair")
                        } catch MCPError.transportError(let underlying) {
                            precondition(
                                (underlying as? Errno) == .brokenPipe,
                                "Expected Errno.brokenPipe, got \(underlying)")
                        }
                    }

                    let flags = fcntl(output0, F_GETFL)
                    precondition(flags >= 0 && fcntl(output0, F_SETFL, flags | O_NONBLOCK) == 0)
                    do {
                        try await transport.send(Data("{}".utf8))
                        preconditionFailure("Expected EPIPE on pre-closed non-blocking socket pair")
                    } catch MCPError.transportError(let underlying) {
                        precondition(
                            (underlying as? Errno) == .brokenPipe,
                            "Expected Errno.brokenPipe, got \(underlying)")
                    }

                    let previousHandler = signal(SIGPIPE, SIG_DFL)
                    precondition(
                        previousHandler == nil,
                        "StdioTransport must not modify process-wide SIGPIPE disposition")

                    await transport.disconnect()
                }
            }

            private static func assertPeerClosingPipeMidFrameThrowsEPIPE(nonBlocking: Bool) async throws {
                StdioTransportTests.requireDefaultUnblockedSIGPIPE()
                let (input, writer) = try CloseOnExec.makePipe()
                let (reader, output) = try CloseOnExec.makePipe()
                defer {
                    try? input.close()
                    try? writer.close()
                    try? output.close()
                }
                if nonBlocking {
                    let flags = fcntl(output.rawValue, F_GETFL)
                    precondition(flags >= 0 && fcntl(output.rawValue, F_SETFL, flags | O_NONBLOCK) == 0)
                }
                let transport = StdioTransport(input: input, output: output, logger: nil)
                try await transport.connect()

                // Exceed the 1 MiB default pipe capacity of 64 KiB-page Linux kernels
                // (PIPE_DEF_BUFFERS = 16 pages) so the first send fills the pipe and
                // suspends mid-frame waiting for room.
                let firstSend = Task {
                    try await transport.send(Data(repeating: UInt8(ascii: "a"), count: 2 * 1024 * 1024))
                }
                let deadline = ContinuousClock.now + .seconds(30)
                while await transport.sendWaitCount == 0 && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let waits = await transport.sendWaitCount
                let firstInFlight = await transport.activeSends
                precondition(waits > 0 && firstInFlight == 1)

                // Queue a second send behind the suspended writer to verify releaseOutput()
                // hands off cleanly after EPIPE and both sends fail with Errno.brokenPipe.
                let secondSend = Task {
                    try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
                }
                while await transport.activeSends < 2 && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let bothInFlight = await transport.activeSends
                precondition(bothInFlight == 2)

                try reader.close()

                for (index, pending) in [firstSend, secondSend].enumerated() {
                    let result = await outcome(within: .seconds(30)) {
                        try await pending.value
                    }
                    precondition(
                        !result.didTimeOut,
                        "Timed out waiting for EPIPE on send \(index) after peer closed mid-frame")
                    precondition(
                        Self.transportErrno(result) == .brokenPipe,
                        "Expected Errno.brokenPipe for send \(index), got \(result)")
                }
                let remaining = await transport.activeSends
                precondition(remaining == 0)
                let disconnected = await outcome(within: .seconds(30)) {
                    await transport.disconnect()
                }
                precondition(!disconnected.didTimeOut, "Timed out waiting for disconnect()")
            }

            @Test(
                "Peer closing the pipe mid-frame throws EPIPE for active and queued sends without terminating the process",
                .timeLimit(.minutes(2)),
                arguments: DescriptorMode.allCases)
            func testPeerClosingPipeMidFrameThrowsEPIPEWithoutSIGPIPE(mode: DescriptorMode) async {
                switch mode {
                case .blocking:
                    await #expect(processExitsWith: .success) {
                        try await Self.assertPeerClosingPipeMidFrameThrowsEPIPE(nonBlocking: false)
                    }
                case .nonBlocking:
                    await #expect(processExitsWith: .success) {
                        try await Self.assertPeerClosingPipeMidFrameThrowsEPIPE(nonBlocking: true)
                    }
                }
            }
        #endif

        @Test(
            "PollReadinessMonitor wakes write waiters when a full pipe's read end closes (POLLERR)",
            .timeLimit(.minutes(2)))
        func testPollReadinessWakesWriteWaiterOnFullPipePeerClose() async throws {
            let (reader, writer) = try CloseOnExec.makePipe()
            var readerClosed = false
            defer {
                if !readerClosed { try? reader.close() }
                try? writer.close()
            }
            // Fill the pipe until a non-blocking write returns EAGAIN so POLLOUT is false.
            DescriptorMode.nonBlocking.apply(to: writer)
            let chunk = Data(repeating: UInt8(ascii: "p"), count: 4096)
            while true {
                do {
                    _ = try chunk.withUnsafeBytes { try writer.write($0) }
                } catch let error as Errno where error == .resourceTemporarilyUnavailable {
                    break
                }
            }

            let queue = DispatchQueue(label: "mcp.test.poll-readiness.write")
            let monitor = try PollReadinessMonitor.shared()
            let writable = try DescriptorReadiness(writer, for: .write, queue: queue, pollMonitor: monitor)
            var waiter: Task<Void, Swift.Error>?
            var bodyError: (any Swift.Error)?
            do {
                #expect(!writable.isReadyNow())

                let task = Task {
                    try await writable.wait(cancellable: false)
                }
                waiter = task
                #expect(await eventually { writable.isPollingInMonitor })
                readerClosed = true
                try reader.close()

                let woke = await outcome(within: .seconds(30)) {
                    try await task.value
                }
                #expect(!woke.didTimeOut, "PollReadinessMonitor failed to wake full-pipe writer on POLLERR")
                #expect(woke.error == nil, "Got \(woke)")
            } catch {
                bodyError = error
            }
            waiter?.cancel()
            await writable.close()
            if let waiter {
                _ = await waiter.result
            }
            if let bodyError {
                throw bodyError
            }
        }

        @Test(
            "PollReadinessMonitor wakes read waiters on data/EOF and handles cancellation, POLLNVAL, and close()",
            .timeLimit(.minutes(2)))
        func testPollReadinessReadCancelInvalidAndClose() async throws {
            let queue = DispatchQueue(label: "mcp.test.poll-readiness.lifecycle")
            let monitor = try PollReadinessMonitor.shared()

            // 1. Read readiness on data (POLLIN) and EOF (POLLHUP) with a second idle pipe watched.
            do {
                let (readerA, writerA) = try CloseOnExec.makePipe()
                let (readerB, writerB) = try CloseOnExec.makePipe()
                var writerAClosed = false
                defer {
                    try? readerA.close()
                    if !writerAClosed { try? writerA.close() }
                    try? readerB.close()
                    try? writerB.close()
                }
                let readableA = try DescriptorReadiness(readerA, for: .read, queue: queue, pollMonitor: monitor)
                let readableB = try DescriptorReadiness(readerB, for: .read, queue: queue, pollMonitor: monitor)
                var waiters: [Task<Void, Swift.Error>] = []
                var bodyError: (any Swift.Error)?
                do {
                    #expect(!readableA.isReadyNow())
                    #expect(!readableB.isReadyNow())

                    let waitA = Task { try await readableA.wait(cancellable: true) }
                    let waitB = Task { try await readableB.wait(cancellable: true) }
                    waiters.append(contentsOf: [waitA, waitB])
                    #expect(await eventually { readableA.isPollingInMonitor && readableB.isPollingInMonitor })

                    try writerA.writeAll(Data("x".utf8))
                    let wokeA = await outcome(within: .seconds(30)) { try await waitA.value }
                    #expect(!wokeA.didTimeOut && wokeA.error == nil)
                    #expect(await eventually { readableB.isPollingInMonitor })

                    // Drain byte, then verify EOF (POLLHUP) wakes readableA.
                    var byte: UInt8 = 0
                    _ = try withUnsafeMutableBytes(of: &byte) { try readerA.read(into: $0) }
                    let waitEOF = Task { try await readableA.wait(cancellable: true) }
                    waiters.append(waitEOF)
                    #expect(await eventually { readableA.isPollingInMonitor })
                    writerAClosed = true
                    try writerA.close()
                    let wokeEOF = await outcome(within: .seconds(30)) { try await waitEOF.value }
                    #expect(!wokeEOF.didTimeOut && wokeEOF.error == nil)

                    // readableB stayed parked until cancelled.
                    waitB.cancel()
                    let cancelledB = await outcome(within: .seconds(30)) { try await waitB.value }
                    #expect(cancelledB.error is CancellationError)
                } catch {
                    bodyError = error
                }
                for waiter in waiters {
                    waiter.cancel()
                }
                await readableA.close()
                await readableB.close()
                for waiter in waiters {
                    _ = await waiter.result
                }
                if let bodyError {
                    throw bodyError
                }
            }

            // 2. close() resumes pending waiters with connectionClosed and releases the descriptor.
            do {
                let (reader, writer) = try CloseOnExec.makePipe()
                defer {
                    try? reader.close()
                    try? writer.close()
                }
                let readable = try DescriptorReadiness(reader, for: .read, queue: queue, pollMonitor: monitor)
                let waiting = Task { try await readable.wait(cancellable: false) }
                #expect(await eventually { readable.isPollingInMonitor })
                await readable.close()
                #expect(!readable.isPollingInMonitor)
                let result = await outcome(within: .seconds(30)) { try await waiting.value }
                #expect(result.mcpError == .connectionClosed)
            }

            // 3. Closed descriptor (POLLNVAL) wakes immediately through both readinessNow() and
            //    PollReadinessMonitor (via afterWouldBlock: true), and afterWouldBlock observes
            //    pre-cancellation. Duplicate onto a high descriptor number so parallel tests cannot
            //    reuse the closed fd in between.
            do {
                let (reader, writer) = try CloseOnExec.makePipe()
                defer {
                    try? reader.close()
                    try? writer.close()
                }
                let highFD = try #require(
                    [Int32(4224), 576, 160].lazy
                        .map { fcntl(reader.rawValue, F_DUPFD_CLOEXEC, $0) }
                        .first(where: { $0 >= 0 })
                )
                var highClosed = false
                defer {
                    if !highClosed { _ = close(highFD) }
                }
                let readable = try DescriptorReadiness(
                    FileDescriptor(rawValue: highFD), for: .read, queue: queue, pollMonitor: monitor)
                let cancelledAfterWouldBlock = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await readable.wait(cancellable: true, afterWouldBlock: true)
                }
                let cancelledResult = await outcome(within: .seconds(30)) {
                    try await cancelledAfterWouldBlock.value
                }
                #expect(cancelledResult.error is CancellationError)

                highClosed = true
                _ = close(highFD)
                let invalidMonitorResult = await outcome(within: .seconds(30)) {
                    try await readable.wait(cancellable: true, afterWouldBlock: true)
                }
                #expect(!invalidMonitorResult.didTimeOut && invalidMonitorResult.error == nil)
                let invalidDirectResult = await outcome(within: .seconds(30)) {
                    try await readable.wait(cancellable: true)
                }
                #expect(!invalidDirectResult.didTimeOut && invalidDirectResult.error == nil)
                await readable.close()
            }
        }

        @Test("CloseOnExec helpers mark pipes, Unix socket pairs, and duplicates with FD_CLOEXEC")
        func testCloseOnExecHelpersSetFlag() throws {
            let (readEnd, writeEnd) = try CloseOnExec.makePipe()
            let dupWrite = try CloseOnExec.duplicate(writeEnd.rawValue)
            let (sock0, sock1) = try CloseOnExec.makeUnixSocketPair()
            defer {
                try? readEnd.close()
                try? writeEnd.close()
                try? dupWrite.close()
                _ = close(sock0)
                _ = close(sock1)
            }
            for fd in [readEnd.rawValue, writeEnd.rawValue, dupWrite.rawValue, sock0, sock1] {
                let flags = fcntl(fd, F_GETFD)
                #expect(flags >= 0 && (flags & FD_CLOEXEC) != 0)
            }
        }
    #endif

    // MARK: - Windows

    // They check CR LF framing and the I/O threads, which only the Windows transport has.
    // Their cleanup closes the writer before the input: that ends a read a failure left waiting,
    // and closing the input would wait for that read.
    #if canImport(WinSDK)
        @Test(
            "CR LF ends a message as LF does, when a read ends at any byte",
            .timeLimit(.minutes(2)))
        func testCRLFFraming() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var messages = stream.makeAsyncIterator()

            // The empty lines are skipped, and the last message ends with LF only.
            let expected = [Data(#"{"id":1}"#.utf8), Data(#"{"id":2}"#.utf8), Data(#"{"id":3}"#.utf8)]
            let bytes = Data("{\"id\":1}\r\n\r\n{\"id\":2}\r\n\n{\"id\":3}\n".utf8)
            for split in 1..<bytes.count {
                // The transport reads the first part before the rest is written.
                let before = await transport.receivedByteCount
                try writer.writeAll(bytes[..<split])
                #expect(await eventually { await transport.receivedByteCount == before + split })
                try writer.writeAll(bytes[split...])
                for message in expected {
                    #expect(try await messages.next() == message, "Split at byte \(split)")
                }
            }
            await transport.disconnect()
        }

        @Test(
            "The CR of a CR LF doesn't count toward the message limit",
            .timeLimit(.minutes(2)), arguments: [false, true])
        func testCRLFAtLimit(splitsCRLF: Bool) async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let limit = 1024
            let transport = StdioTransport(
                input: input, output: output, maximumMessageLength: limit, logger: nil)
            try await transport.connect()
            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var messages = stream.makeAsyncIterator()

            let atLimit = Data(repeating: UInt8(ascii: "a"), count: limit)
            if splitsCRLF {
                try writer.writeAll(atLimit + Data("\r".utf8))
                #expect(await eventually { await transport.receivedByteCount == limit + 1 })
                try writer.writeAll(Data("\n".utf8))
            } else {
                try writer.writeAll(atLimit + Data("\r\n".utf8))
            }
            #expect(try await messages.next() == atLimit)

            // One byte more is too long.
            try writer.writeAll(atLimit + Data("a\r\n".utf8))
            await #expect(throws: MCPError.internalError(StdioTransport.messageTooLong(limit: limit))) {
                _ = try await messages.next()
            }
            await transport.disconnect()
        }

        @Test(
            "The end of the input logs how many bytes of an unterminated message it discards",
            .timeLimit(.minutes(2)), arguments: ["", "{\"secret\": \"é", "\r"], [false, true])
        func testUnterminatedMessageAtEndOfInput(tail: String, isFile: Bool) async throws {
            // A pipe ends with ERROR_BROKEN_PIPE, a file with a read of zero bytes.
            let bytes = Data("{}\r\n\(tail)".utf8)
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("mcp-stdio-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let input: FileDescriptor
            if isFile {
                try bytes.write(to: fileURL)
                input = try FileDescriptor.open(FilePath(fileURL.path), .readOnly, options: .closeOnExec)
            } else {
                let writer: FileDescriptor
                (input, writer) = try CloseOnExec.makePipe()
                try writer.writeAll(bytes)
                try writer.close()
            }
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let log = CapturingLogHandler(minimumLevel: .notice)
            let logger = Logger(label: "mcp.test.stdio-eof", factory: { _ in log })
            let transport = StdioTransport(input: input, output: output, logger: logger)
            try await transport.connect()
            let (messages, outcome) = await Self.collect(await transport.receive())
            #expect(outcome.error == nil && !outcome.didTimeOut)
            #expect(messages == [Data("{}".utf8)])

            let entry = try #require(log.entries.first)
            #expect(log.entries.count == 1)
            if tail.isEmpty {
                #expect(entry.message == "EOF received")
            } else {
                #expect(entry.message == "EOF received with unterminated bytes")
                #expect(entry.metadata == ["discardedBytes": "\(tail.utf8.count)"])
            }
            await transport.disconnect()
        }

        /// The kinds of pipe a parent process may pass as standard input.
        enum PipeMode: CaseIterable, Sendable {
            case byte
            /// Each write is a message, and a read returns at most one.
            case message
        }

        /// A pipe with a read end for the transport, and a write end for `WriteFile`: the C
        /// runtime skips a write of zero bytes.
        private static func makePipe(_ mode: PipeMode) throws -> (input: FileDescriptor, writer: Win32Handle) {
            let name = Array("\\\\.\\pipe\\mcp-test-\(UUID().uuidString)".utf16) + [0]
            let pipeMode = mode == .byte ? PIPE_TYPE_BYTE : PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE
            let reader = try #require(
                CreateNamedPipeW(
                    name, DWORD(PIPE_ACCESS_INBOUND), DWORD(pipeMode | PIPE_WAIT), 1, 0, 1 << 20, 0, nil))
            try #require(reader != INVALID_HANDLE_VALUE, "Win32 error \(GetLastError())")
            let writer = CreateFileW(
                name, DWORD(GENERIC_WRITE), 0, nil, DWORD(OPEN_EXISTING), 0, nil)
            guard let writer, writer != INVALID_HANDLE_VALUE else {
                let error = Win32Error(code: GetLastError())
                CloseHandle(reader)
                throw error
            }
            // The descriptor owns the handle once this succeeds.
            let descriptor = _open_osfhandle(Int(bitPattern: reader), _O_RDONLY)
            guard descriptor != -1 else {
                CloseHandle(writer)
                CloseHandle(reader)
                throw Errno.badFileDescriptor
            }
            return (FileDescriptor(rawValue: descriptor), Win32Handle(value: writer))
        }

        /// Writes `data` with one `WriteFile` call, also when it is empty.
        private static func write(_ data: Data, to writer: Win32Handle) throws {
            var written: DWORD = 0
            let succeeded = Array(data).withUnsafeBytes {
                WriteFile(writer.value, $0.baseAddress, DWORD($0.count), &written, nil)
            }
            try #require(succeeded, "Win32 error \(GetLastError())")
            #expect(Int(written) == data.count)
        }

        @Test(
            "A write of zero bytes to the input pipe doesn't end the stream",
            .timeLimit(.minutes(2)), arguments: PipeMode.allCases)
        func testEmptyWriteToInput(mode: PipeMode) async throws {
            let (input, writer) = try Self.makePipe(mode)
            let (reader, output) = try CloseOnExec.makePipe()
            var writerIsOpen = true
            defer {
                if writerIsOpen { CloseHandle(writer.value) }
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var messages = stream.makeAsyncIterator()

            // Only a message-mode pipe ends a waiting read for an empty write.
            let emptyReads = mode == .message ? 1 : 0
            try Self.write(Data(), to: writer)
            #expect(await eventually { await transport.readCount >= emptyReads })
            // Between two parts of a message too.
            try Self.write(Data("{".utf8), to: writer)
            #expect(await eventually { await transport.receivedByteCount == 1 })
            try Self.write(Data(), to: writer)
            #expect(await eventually { await transport.readCount >= 2 * emptyReads + 1 })
            try Self.write(Data("}\n".utf8), to: writer)
            #expect(try await messages.next() == Data("{}".utf8))

            // Closing the pipe still ends it.
            writerIsOpen = false
            CloseHandle(writer.value)
            #expect(try await messages.next() == nil)
            await transport.disconnect()
        }

        @Test(
            "A message-mode pipe's message that is larger than the read buffer arrives whole",
            .timeLimit(.minutes(2)))
        func testLargeMessageOnMessageModePipe() async throws {
            let (input, writer) = try Self.makePipe(.message)
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                CloseHandle(writer.value)
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            let stream: AsyncThrowingStream<Data, Swift.Error> = await transport.receive()
            var messages = stream.makeAsyncIterator()

            // The read buffer is 64 KiB, so the first reads end with ERROR_MORE_DATA. The
            // pipe's buffer is larger, so the write doesn't wait for them.
            let message = Data(repeating: UInt8(ascii: "a"), count: 200_000)
            try Self.write(message + Data("\n".utf8), to: writer)
            #expect(try await messages.next() == message)
            #expect(await transport.readCount >= 4)
            await transport.disconnect()
        }

        @Test("Sending after the peer closes the pipe throws EPIPE", .timeLimit(.minutes(2)))
        func testSendAfterPeerClosesThrows() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            try reader.close()

            let payloads = [
                Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8),
                Data(),
                // Larger than the pipe's buffer.
                Data(repeating: UInt8(ascii: "x"), count: 128 * 1024),
            ]
            for payload in payloads {
                let result = await outcome(within: .seconds(30)) { try await transport.send(payload) }
                #expect(Self.transportErrno(result) == .brokenPipe, "Got \(result)")
            }
            #expect(await transport.activeSends == 0)
            await transport.disconnect()
        }

        /// The code of the `Win32Error` that a result carries in a `transportError`.
        private static func win32Code(_ outcome: Outcome<Void>) -> DWORD? {
            guard case .transportError(let error) = outcome.mcpError else { return nil }
            return (error as? Win32Error)?.code
        }

        @Test(
            "A failed read finishes the stream with transportError and its code; sends still work",
            .timeLimit(.minutes(2)))
        func testFailedReadFinishesWithWin32Error() async throws {
            // The write end of a pipe: a read from it fails with ERROR_ACCESS_DENIED.
            let (otherEnd, input) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? otherEnd.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            let (messages, outcome) = await Self.collect(await transport.receive())
            #expect(!outcome.didTimeOut)
            #expect(messages.isEmpty)
            #expect(Self.win32Code(outcome) == DWORD(ERROR_ACCESS_DENIED), "Got \(outcome)")
            // Logs and descriptions keep the code.
            let error = try #require(outcome.mcpError)
            #expect(error.description.contains("Win32Error(5)"))
            #expect(LogRedaction.error(Win32Error(code: DWORD(ERROR_ACCESS_DENIED))) == "Win32Error(5)")

            // The output is a descriptor of its own: sends go on until disconnect().
            try await transport.send(Data("{}".utf8))
            #expect(try await Self.read(reader, upTo: 3) == Data("{}\n".utf8))
            await transport.disconnect()
            await #expect(throws: MCPError.connectionClosed) { try await transport.send(Data("{}".utf8)) }
        }

        @Test("A failed write throws transportError with its code", .timeLimit(.minutes(2)))
        func testFailedWriteThrowsWin32Error() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            // The read end of a pipe: a write to it fails with ERROR_ACCESS_DENIED.
            let (output, otherEnd) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? output.close()
                try? otherEnd.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            let result = await outcome(within: .seconds(30)) { try await transport.send(Data("{}".utf8)) }
            #expect(Self.win32Code(result) == DWORD(ERROR_ACCESS_DENIED), "Got \(result)")
            #expect(await transport.activeSends == 0)
            await transport.disconnect()
        }

        @Test("A write that succeeds without writing anything fails the send", .timeLimit(.minutes(2)))
        func testWriteOfZeroBytesThrows() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            // In this mode, WriteFile reports success with zero bytes when the pipe is full.
            let handle = try #require(HANDLE(bitPattern: _get_osfhandle(output.rawValue)))
            var mode = DWORD(PIPE_NOWAIT)
            try #require(
                SetNamedPipeHandleState(handle, &mode, nil, nil), "Win32 error \(GetLastError())")
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            // Nothing reads the other end, and the message is larger than the pipe's buffer.
            let message = Data(repeating: UInt8(ascii: "a"), count: 512 * 1024)
            let result = await outcome(within: .seconds(30)) { try await transport.send(message) }
            #expect(Self.win32Code(result) == DWORD(ERROR_WRITE_FAULT), "Got \(result)")
            #expect(await transport.activeSends == 0)
            await transport.disconnect()
        }

        @Test(
            "Every concurrent disconnect() returns only once the threads have stopped reading and writing",
            .timeLimit(.minutes(2)))
        func testConcurrentDisconnects() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            try await transport.connect()
            // Nothing reads or writes the other ends, so both threads block.
            let send = Task { try await transport.send(Data(repeating: 65, count: 512 * 1024)) }
            #expect(await eventually { await transport.activeSends == 1 })

            let disconnects = (0..<8).map { _ in
                Task {
                    await transport.disconnect()
                    let stoppedReading = await transport.reader == nil
                    let stoppedWriting = await transport.writer == nil
                    let sends = await transport.activeSends
                    return stoppedReading && stoppedWriting && sends == 0
                }
            }
            for disconnect in disconnects {
                let result = await outcome(within: .seconds(30)) { await disconnect.value }
                guard case .returned(let hadStopped) = result else {
                    Issue.record("disconnect() did not return")
                    continue
                }
                #expect(hadStopped)
            }
            let sent = await outcome(within: .seconds(30)) { try await send.value }
            #expect(sent.mcpError == .connectionClosed, "Got \(sent)")
        }

        @Test(
            "disconnect() in a cancelled task pauses between its attempts to end a read",
            .timeLimit(.minutes(2)))
        func testDisconnectInCancelledTask() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            let transport = StdioTransport(input: input, output: output, logger: nil)
            // Hold the reader thread before its read, so that no attempt can end it yet.
            let isBeforeRead = Closing()
            let startRead = DispatchSemaphore(value: 0)
            // Also after a failure, or the reader thread would stay parked in the hook.
            defer { startRead.signal() }
            await transport.setBeforeRead {
                isBeforeRead.set()
                startRead.wait()
            }
            try await transport.connect()
            let readerThread = try #require(await transport.reader)
            #expect(await eventually { isBeforeRead.isSet })

            let disconnecting = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                await transport.disconnect()
            }
            // There is a pause between two attempts, and it must not end early.
            #expect(await eventually { readerThread.cancelAttempts >= 3 })
            #expect(readerThread.skippedPauses == 0)

            startRead.signal()
            let disconnected = await outcome(within: .seconds(30)) { await disconnecting.value }
            #expect(!disconnected.didTimeOut)
            #expect(await transport.reader == nil)
        }

        /// `CancelSynchronousIo` does nothing when the thread isn't in a call, so a transport
        /// that cancelled only once would leave this read, and its thread, waiting forever.
        @Test(
            "A read that starts after the transport began to cancel still ends",
            .timeLimit(.minutes(2)), arguments: [false, true])
        func testReadStartingAfterCancellation(disconnects: Bool) async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            weak var readerThread: IOThread?
            // Hold the reader thread between its check of `closing` and its `ReadFile` call.
            let isBeforeRead = Closing()
            let startRead = DispatchSemaphore(value: 0)
            var disconnecting: Task<Void, Never>?
            do {
                let transport = StdioTransport(input: input, output: output, logger: nil)
                await transport.setBeforeRead {
                    isBeforeRead.set()
                    startRead.wait()
                }
                try await transport.connect()
                readerThread = await transport.reader
                #expect(await eventually { isBeforeRead.isSet })
                if disconnects {
                    disconnecting = Task { await transport.disconnect() }
                }
            }
            // The transport cancels now, while there is no call to end. A second attempt shows
            // that it doesn't stop after the first.
            let retried = await eventually { [weak readerThread] in
                (readerThread?.cancelAttempts ?? 0) >= 2
            }
            #expect(retried)
            startRead.signal()

            // The writer stays open and silent, so only a cancellation ends the read. The
            // thread retains its object until it exits.
            let deadline = ContinuousClock.now + .seconds(30)
            while readerThread != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(readerThread == nil, "The reader thread still waits in its read")
            await disconnecting?.value
        }

        /// When a test releases a transport.
        private enum ReleasePoint {
            /// Right after `connect()`, usually before the reader thread runs.
            case connected
            /// After a message, when the reader thread waits in its next read or is about to.
            case received(writer: FileDescriptor)
            /// After the end of the input, when the reader thread has nothing left to do.
            case endOfInput
        }

        /// Whether the threads of a transport end after it is released without `disconnect()`.
        private static func threadsEndAfterRelease(
            input: FileDescriptor, output: FileDescriptor, at point: ReleasePoint
        ) async throws -> Bool {
            weak var readerThread: IOThread?
            weak var writerThread: IOThread?
            let stream: AsyncThrowingStream<Data, Swift.Error>
            do {
                let transport = StdioTransport(input: input, output: output, logger: nil)
                try await transport.connect()
                readerThread = await transport.reader
                writerThread = await transport.writer
                stream = await transport.receive()
                switch point {
                case .connected:
                    break
                case .received(let writer):
                    try writer.writeAll(Data("{}\n".utf8))
                    for try await _ in stream { break }
                case .endOfInput:
                    for try await _ in stream {}
                }
            }
            // Each thread retains its object until it exits.
            let deadline = ContinuousClock.now + .seconds(30)
            while readerThread != nil || writerThread != nil {
                guard ContinuousClock.now < deadline else { return false }
                try await Task.sleep(for: .milliseconds(5))
            }
            // The stream has finished, so this returns.
            for try await _ in stream {}
            return true
        }

        @Test(
            "Releasing a connected transport without disconnect() ends its threads and its stream",
            .timeLimit(.minutes(2)))
        func testReleaseWithoutDisconnect() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? writer.close()
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            // Where the reader thread is at the release varies, so one try would cover little.
            for _ in 0..<25 {
                // Stops at the first failure, as each one takes the whole deadline.
                try #require(
                    try await Self.threadsEndAfterRelease(input: input, output: output, at: .connected))
                try #require(
                    try await Self.threadsEndAfterRelease(
                        input: input, output: output, at: .received(writer: writer)))
            }
        }

        @Test(
            "Releasing a transport without disconnect() after the end of the input ends its threads",
            .timeLimit(.minutes(2)))
        func testReleaseAfterEndOfInput() async throws {
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            defer {
                try? input.close()
                try? reader.close()
                try? output.close()
            }
            try writer.close()
            #expect(try await Self.threadsEndAfterRelease(input: input, output: output, at: .endOfInput))
        }
    #endif
}
