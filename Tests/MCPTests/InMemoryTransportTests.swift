import Foundation
import Logging
import Testing

@testable import MCP

@Suite("InMemory Transport Tests")
struct InMemoryTransportTests {

    @Test("Create connected pair")
    func testCreateConnectedPair() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        // Verify both transports can be connected
        try await clientTransport.connect()
        try await serverTransport.connect()

        // Clean up
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Connect without pairing throws notConnected")
    func testConnectWithoutPairing() async throws {
        let transport = InMemoryTransport()

        // Attempt to connect without pairing should throw
        await #expect(throws: MCPError.notConnected) {
            try await transport.connect()
        }
    }

    @Test("A second connect() throws alreadyConnected")
    func testMultipleConnectCalls() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        await #expect(throws: MCPError.alreadyConnected) {
            try await clientTransport.connect()
        }

        // Clean up
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Send and receive messages")
    func testSendAndReceiveMessages() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Start receiving on server
        let serverReceiveTask = Task {
            var messages: [Data] = []
            for try await message in await serverTransport.receive() {
                messages.append(message)
                if messages.count >= 3 {
                    break
                }
            }
            return messages
        }

        // Send messages from client
        let message1 = "Hello".data(using: .utf8)!
        let message2 = "World".data(using: .utf8)!
        let message3 = "!".data(using: .utf8)!

        try await clientTransport.send(message1)
        try await clientTransport.send(message2)
        try await clientTransport.send(message3)

        // Wait for messages to be received
        let receivedMessages = try await serverReceiveTask.value

        #expect(receivedMessages.count == 3)
        #expect(receivedMessages[0] == message1)
        #expect(receivedMessages[1] == message2)
        #expect(receivedMessages[2] == message3)

        // Clean up
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Bidirectional communication")
    func testBidirectionalCommunication() async throws {
        let (transport1, transport2) = InMemoryTransport.makePair()

        try await transport1.connect()
        try await transport2.connect()

        // Set up receivers
        let receive1Task = Task {
            var messages: [String] = []
            for try await data in await transport1.receive() {
                if let message = String(data: data, encoding: .utf8) {
                    messages.append(message)
                    if messages.count >= 2 {
                        break
                    }
                }
            }
            return messages
        }

        let receive2Task = Task {
            var messages: [String] = []
            for try await data in await transport2.receive() {
                if let message = String(data: data, encoding: .utf8) {
                    messages.append(message)
                    if messages.count >= 2 {
                        break
                    }
                }
            }
            return messages
        }

        // Send messages in both directions
        try await transport1.send("From transport 1 - message 1".data(using: .utf8)!)
        try await transport2.send("From transport 2 - message 1".data(using: .utf8)!)
        try await transport1.send("From transport 1 - message 2".data(using: .utf8)!)
        try await transport2.send("From transport 2 - message 2".data(using: .utf8)!)

        // Verify both sides received messages
        let messages1 = try await receive1Task.value
        let messages2 = try await receive2Task.value

        #expect(messages1.count == 2)
        #expect(messages1[0] == "From transport 2 - message 1")
        #expect(messages1[1] == "From transport 2 - message 2")

        #expect(messages2.count == 2)
        #expect(messages2[0] == "From transport 1 - message 1")
        #expect(messages2[1] == "From transport 1 - message 2")

        // Clean up
        await transport1.disconnect()
        await transport2.disconnect()
    }

    @Test("Send without connection throws notConnected")
    func testSendWithoutConnection() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        // Try to send without connecting
        await #expect(throws: MCPError.notConnected) {
            try await clientTransport.send("test".data(using: .utf8)!)
        }

        // Clean up (connect server to avoid dangling connections)
        try await serverTransport.connect()
        await serverTransport.disconnect()
    }

    @Test("Disconnect stops message stream")
    func testDisconnectStopsMessageStream() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Start receiving
        let received = Counter()
        let receiveTask = Task {
            do {
                for try await _ in await serverTransport.receive() {
                    await received.increment()
                }
            } catch {
                // Expected when disconnected
            }
            return await received.value
        }

        // Send a message
        try await clientTransport.send("message".data(using: .utf8)!)

        #expect(await eventually { await received.value >= 1 })

        // Disconnect
        await serverTransport.disconnect()

        // The receive stream should complete
        let messageCount = await receiveTask.value
        #expect(messageCount >= 1)
    }

    @Test("Peer disconnection handling")
    func testPeerDisconnectionHandling() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Start receiving on server
        let receiveTask = Task { () -> Swift.Error? in
            do {
                for try await _ in await serverTransport.receive() {
                    // Keep receiving
                }
                return nil
            } catch {
                return error
            }
        }

        // Give a moment for the receive stream to be set up
        try await Task.sleep(for: .milliseconds(10))

        // Disconnect client (peer)
        await clientTransport.disconnect()
        
        receiveTask.cancel()
    }

    @Test("A peer that disconnects before this side connects closes it")
    func testPeerDisconnectsBeforeConnect() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await serverTransport.connect()
        await serverTransport.disconnect()

        // The client never connected; the pair is closed for good.
        await #expect(throws: MCPError.connectionClosed) {
            try await clientTransport.connect()
        }
        await #expect(throws: MCPError.connectionClosed) {
            try await clientTransport.send(Data("message".utf8))
        }
        let ended = await outcome(within: .seconds(10)) {
            for try await _ in await clientTransport.receive() {}
        }
        #expect(ended.mcpError == .connectionClosed)
    }

    @Test("Disconnected transport pairs break their cycle and deallocate")
    func testDisconnectedPairDeallocates() async throws {
        weak var weakClient: InMemoryTransport?
        weak var weakServer: InMemoryTransport?

        do {
            let (client, server) = InMemoryTransport.makePair()
            weakClient = client
            weakServer = server
            try await client.connect()
            try await server.connect()
            await client.disconnect()
        }
        #expect(weakClient == nil)
        #expect(weakServer == nil)

        // Also when disconnected before either side connects.
        do {
            let (client, server) = InMemoryTransport.makePair()
            weakClient = client
            weakServer = server
            await server.disconnect()
        }
        #expect(weakClient == nil)
        #expect(weakServer == nil)
    }

    @Test("Dropped transport pairs deallocate and finish receive streams without calling disconnect()")
    func testDroppedPairDeallocatesWithoutDisconnect() async throws {
        weak var weakClient: InMemoryTransport?
        weak var weakServer: InMemoryTransport?

        // Connected pair with buffered unread messages dropped while consumers hold receive() streams.
        let clientStream: AsyncThrowingStream<Data, Swift.Error>
        let serverStream: AsyncThrowingStream<Data, Swift.Error>
        let clientPayload = Data(repeating: 0xAB, count: 4096)
        let serverPayload = Data(repeating: 0xCD, count: 4096)
        do {
            let (client, server) = InMemoryTransport.makePair()
            weakClient = client
            weakServer = server
            clientStream = await client.receive()
            serverStream = await server.receive()
            try await client.connect()
            try await server.connect()
            try await client.send(clientPayload)
            try await server.send(serverPayload)
        }
        let pairDeadline = ContinuousClock.now + .seconds(30)
        while (weakClient != nil || weakServer != nil) && ContinuousClock.now < pairDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakClient == nil)
        #expect(weakServer == nil)

        // Buffered payloads drain and both streams terminate without hanging.
        let clientDrained = await outcome(within: .seconds(30)) {
            var items: [Data] = []
            do {
                for try await data in clientStream { items.append(data) }
            } catch MCPError.connectionClosed {
                // Expected if peer deallocated first.
            }
            return items
        }
        if case .returned(let items) = clientDrained {
            #expect(items == [serverPayload])
        } else {
            Issue.record("Expected clientStream to drain serverPayload cleanly, got \(clientDrained)")
        }
        let serverDrained = await outcome(within: .seconds(30)) {
            var items: [Data] = []
            do {
                for try await data in serverStream { items.append(data) }
            } catch MCPError.connectionClosed {
                // Expected if peer deallocated first.
            }
            return items
        }
        if case .returned(let items) = serverDrained {
            #expect(items == [clientPayload])
        } else {
            Issue.record("Expected serverStream to drain clientPayload cleanly, got \(serverDrained)")
        }

        // Never-connected pair dropped without disconnect().
        let idleClientStream: AsyncThrowingStream<Data, Swift.Error>
        let idleServerStream: AsyncThrowingStream<Data, Swift.Error>
        do {
            let (client, server) = InMemoryTransport.makePair()
            weakClient = client
            weakServer = server
            idleClientStream = await client.receive()
            idleServerStream = await server.receive()
        }
        let idleDeadline = ContinuousClock.now + .seconds(30)
        while (weakClient != nil || weakServer != nil) && ContinuousClock.now < idleDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakClient == nil)
        #expect(weakServer == nil)

        let idleClientEnded = await outcome(within: .seconds(30)) {
            for try await _ in idleClientStream {}
        }
        let idleServerEnded = await outcome(within: .seconds(30)) {
            for try await _ in idleServerStream {}
        }
        #expect(!idleClientEnded.didTimeOut)
        #expect(idleClientEnded.error == nil)
        #expect(!idleServerEnded.didTimeOut)
        #expect(idleServerEnded.error == nil)
    }

    @Test("Dropping one unconnected end of a pair keeps the surviving end usable")
    func testDroppingOneEndKeepsSurvivingEndUsable() async throws {
        weak var weakClient: InMemoryTransport?
        let droppedClientStream: AsyncThrowingStream<Data, Swift.Error>
        let server: InMemoryTransport
        do {
            let (client, serverEnd) = InMemoryTransport.makePair()
            weakClient = client
            droppedClientStream = await client.receive()
            server = serverEnd
        }
        let dropDeadline = ContinuousClock.now + .seconds(30)
        while weakClient != nil && ContinuousClock.now < dropDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakClient == nil)

        // The dropped unconnected end's own receive() stream finishes cleanly while server stays open.
        let droppedClientEnded = await outcome(within: .seconds(30)) {
            for try await _ in droppedClientStream {}
        }
        #expect(!droppedClientEnded.didTimeOut)
        #expect(droppedClientEnded.error == nil)

        try await server.connect()
        try await server.send(Data("hello".utf8))
        await server.disconnect()

        await #expect(throws: MCPError.connectionClosed) {
            try await server.send(Data("after-close".utf8))
        }
    }

    @Test("Dropping one connected end closes the pair for the surviving peer")
    func testDroppingOneConnectedEndClosesSurvivingPeer() async throws {
        weak var weakClient: InMemoryTransport?
        let server: InMemoryTransport
        do {
            let (client, serverEnd) = InMemoryTransport.makePair()
            weakClient = client
            server = serverEnd
            try await client.connect()
            try await server.connect()
            try await server.send(Data(repeating: 0xEF, count: 4096))
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while weakClient != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakClient == nil)

        await #expect(throws: MCPError.connectionClosed) {
            try await server.send(Data("after-peer-drop".utf8))
        }
        let stream = await server.receive()
        let ended = await outcome(within: .seconds(30)) {
            for try await _ in stream {}
        }
        #expect(!ended.didTimeOut)
        #expect(ended.mcpError == .connectionClosed)
    }

    @Test("Dropping a connected end before the peer connects closes the pair")
    func testDroppingConnectedEndBeforePeerConnectsClosesPair() async throws {
        weak var weakClient: InMemoryTransport?
        let server: InMemoryTransport
        do {
            let (client, serverEnd) = InMemoryTransport.makePair()
            weakClient = client
            server = serverEnd
            try await client.connect()
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while weakClient != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakClient == nil)

        await #expect(throws: MCPError.connectionClosed) {
            try await server.connect()
        }
        await #expect(throws: MCPError.connectionClosed) {
            try await server.send(Data("after-peer-drop".utf8))
        }
        let stream = await server.receive()
        let ended = await outcome(within: .seconds(30)) {
            for try await _ in stream {}
        }
        #expect(!ended.didTimeOut)
        #expect(ended.mcpError == .connectionClosed)
    }

    @Test("Subsequent sends consistently throw connectionClosed after peer stream terminates")
    func testSubsequentSendsThrowAfterPeerStreamTerminates() async throws {
        let (client, server) = InMemoryTransport.makePair()
        try await client.connect()
        try await server.connect()

        // Cancel a consumer iterating `server.receive()` so the underlying AsyncThrowingStream
        // transitions to `.terminated` without calling `disconnect()`.
        let serverStream = await server.receive()
        let consumer = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            for try await _ in serverStream {}
        }
        _ = try? await consumer.value

        let clientStream = await client.receive()
        // First and all subsequent sends must throw MCPError.connectionClosed (never silently drop).
        for i in 1...3 {
            await #expect(throws: MCPError.connectionClosed) {
                try await client.send(Data("after-terminate-\(i)".utf8))
            }
        }
        // Terminating the peer's stream closes the whole pair: peer sends fail and sender's
        // receive() stream terminates with MCPError.connectionClosed.
        await #expect(throws: MCPError.connectionClosed) {
            try await server.send(Data("peer-after-terminate".utf8))
        }
        let clientEnded = await outcome(within: .seconds(30)) {
            for try await _ in clientStream {}
        }
        #expect(!clientEnded.didTimeOut)
        #expect(clientEnded.mcpError == .connectionClosed)

        await client.disconnect()
        await server.disconnect()
    }

    @Test("Unpaired transport disconnect and deinit finish receive stream and enforce connectionClosed")
    func testUnpairedDisconnectAndDeinit() async throws {
        // Explicit disconnect on unpaired transport transitions to connectionClosed.
        let transport = InMemoryTransport()
        let stream = await transport.receive()
        await transport.disconnect()
        await transport.disconnect()

        let ended = await outcome(within: .seconds(30)) {
            for try await _ in stream {}
        }
        #expect(!ended.didTimeOut)
        #expect(ended.error == nil)
        await #expect(throws: MCPError.connectionClosed) {
            try await transport.connect()
        }
        await #expect(throws: MCPError.connectionClosed) {
            try await transport.send(Data("x".utf8))
        }

        // Dropping an unpaired transport without disconnect finishes its receive stream.
        weak var weakUnpaired: InMemoryTransport?
        let droppedStream: AsyncThrowingStream<Data, Swift.Error>
        do {
            let unpaired = InMemoryTransport()
            weakUnpaired = unpaired
            droppedStream = await unpaired.receive()
        }
        let unpairedDeadline = ContinuousClock.now + .seconds(30)
        while weakUnpaired != nil && ContinuousClock.now < unpairedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(weakUnpaired == nil)
        let droppedEnded = await outcome(within: .seconds(30)) {
            for try await _ in droppedStream {}
        }
        #expect(!droppedEnded.didTimeOut)
        #expect(droppedEnded.error == nil)
    }

    @Test("Concurrent disconnect() and send() on a pair linearize cleanly and finish both streams")
    func testConcurrentDisconnectAndSendLinearize() async throws {
        for _ in 0..<25 {
            let (client, server) = InMemoryTransport.makePair()
            try await client.connect()
            try await server.connect()
            let clientStream = await client.receive()
            let serverStream = await server.receive()

            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for i in 0..<10 {
                        do {
                            try await client.send(Data("c-\(i)".utf8))
                        } catch MCPError.connectionClosed {
                            break
                        } catch {
                            Issue.record("Unexpected client send error: \(error)")
                            break
                        }
                    }
                }
                group.addTask { await client.disconnect() }
                group.addTask { await server.disconnect() }
            }

            // Both streams must already be finished once both disconnect() calls return.
            let clientEnded = await outcome(within: .seconds(30)) {
                do {
                    for try await _ in clientStream {}
                } catch MCPError.connectionClosed {}
            }
            let serverEnded = await outcome(within: .seconds(30)) {
                do {
                    for try await _ in serverStream {}
                } catch MCPError.connectionClosed {}
            }
            #expect(!clientEnded.didTimeOut)
            #expect(clientEnded.error == nil)
            #expect(!serverEnded.didTimeOut)
            #expect(serverEnded.error == nil)
        }
    }

    @Test("Multiple disconnects are safe")
    func testMultipleDisconnects() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Multiple disconnects should be safe
        await clientTransport.disconnect()
        await clientTransport.disconnect()
        await clientTransport.disconnect()

        // Clean up server
        await serverTransport.disconnect()
    }

    @Test("Message queueing before stream creation")
    func testMessageQueueingBeforeStreamCreation() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Send messages before receive stream is created
        try await clientTransport.send("message1".data(using: .utf8)!)
        try await clientTransport.send("message2".data(using: .utf8)!)
        try await clientTransport.send("message3".data(using: .utf8)!)

        // Now create receive stream
        let messages = await serverTransport.receive()
        var receivedMessages: [String] = []

        for try await data in messages {
            if let message = String(data: data, encoding: .utf8) {
                receivedMessages.append(message)
                if receivedMessages.count >= 3 {
                    break
                }
            }
        }

        #expect(receivedMessages.count == 3)
        #expect(receivedMessages[0] == "message1")
        #expect(receivedMessages[1] == "message2")
        #expect(receivedMessages[2] == "message3")

        // Clean up
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Receive after disconnect returns completed stream")
    func testReceiveAfterDisconnect() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Disconnect before receiving
        await serverTransport.disconnect()

        // Create receive stream after disconnect
        let messages = await serverTransport.receive()
        var messageCount = 0

        for try await _ in messages {
            messageCount += 1
        }

        // Stream should complete immediately
        #expect(messageCount == 0)

        // Clean up
        await clientTransport.disconnect()
    }

    @Test("Large message handling")
    func testLargeMessageHandling() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Create a large message (1MB)
        let largeData = Data(repeating: 0xFF, count: 1024 * 1024)

        // Start receiving
        let receiveTask = Task {
            for try await data in await serverTransport.receive() {
                return data
            }
            return Data()
        }

        // Send large message
        try await clientTransport.send(largeData)

        // Verify it was received correctly
        let receivedData = try await receiveTask.value
        #expect(receivedData == largeData)

        // Clean up
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Concurrent send operations")
    func testConcurrentSendOperations() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        // Start receiving
        let receiveTask = Task {
            var messages: [String] = []
            for try await data in await serverTransport.receive() {
                if let message = String(data: data, encoding: .utf8) {
                    messages.append(message)
                    if messages.count >= 10 {
                        break
                    }
                }
            }
            return messages
        }

        // Send messages concurrently
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    try? await clientTransport.send("Message \(i)".data(using: .utf8)!)
                }
            }
        }

        // Verify all messages were received
        let receivedMessages = try await receiveTask.value
        #expect(receivedMessages.count == 10)

        // Check that all messages are present (order may vary due to concurrency)
        let expectedMessages = Set((0..<10).map { "Message \($0)" })
        let actualMessages = Set(receivedMessages)
        #expect(actualMessages == expectedMessages)

        // Clean up
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("Custom logger usage")
    func testCustomLoggerUsage() async throws {
        // Create a custom logger (in real tests, you might use a test logger that captures output)
        let logger = Logger(label: "test.in-memory.transport")

        let (clientTransport, serverTransport) = InMemoryTransport.makePair(
            logger: logger)

        // Verify loggers are set correctly - when a custom logger is provided, it's used for both
        #expect(clientTransport.logger.label == "test.in-memory.transport")
        #expect(serverTransport.logger.label == "test.in-memory.transport")

        // Test basic operations with custom logger
        try await clientTransport.connect()
        try await serverTransport.connect()

        try await clientTransport.send("test".data(using: .utf8)!)

        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }

    @Test("makePair() is synchronous, passes messages both ways, and peer disconnect finishes receive stream")
    func testMakePairSynchronousBidirectionalAndPeerDisconnect() async throws {
        // Assigning to a non-async closure verifies makePair() is synchronous.
        let makeSynchronousPair: () -> (client: InMemoryTransport, server: InMemoryTransport) = {
            InMemoryTransport.makePair()
        }
        let (clientTransport, serverTransport) = makeSynchronousPair()

        try await clientTransport.connect()
        try await serverTransport.connect()

        let clientStream = await clientTransport.receive()
        let serverStream = await serverTransport.receive()
        var clientIterator = clientStream.makeAsyncIterator()
        var serverIterator = serverStream.makeAsyncIterator()

        let clientMessage = Data("from-client".utf8)
        let serverMessage = Data("from-server".utf8)
        try await clientTransport.send(clientMessage)
        try await serverTransport.send(serverMessage)

        #expect(try await serverIterator.next() == clientMessage)
        #expect(try await clientIterator.next() == serverMessage)

        await clientTransport.disconnect()

        let peerStreamEnded = await outcome(within: .seconds(5)) {
            var remaining = serverStream.makeAsyncIterator()
            _ = try await remaining.next()
        }
        #expect(!peerStreamEnded.didTimeOut)
        #expect(peerStreamEnded.mcpError == .connectionClosed)
    }
}
