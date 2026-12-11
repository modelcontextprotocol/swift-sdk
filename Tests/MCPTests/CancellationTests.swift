import Foundation
import Logging
import Testing

@testable import MCP

@Suite("Cancellation Tests")
struct CancellationTests {
    @Test("Client sends CancelledNotification")
    func testClientSendsCancellation() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init()
        )

        // Start server
        try await server.start(transport: serverTransport)

        let pingRequest = Ping.request()
        let received = Flag()
        await server.addNotificationHandler(for: CancelledNotification.self) { message in
            if message.params.requestID == pingRequest.id { await received.set() }
        }

        // Connect client
        _ = try await client.connect(transport: clientTransport)

        // Send a ping request
        let context = try await client.send(pingRequest)

        // Cancel the request
        try await client.cancelRequest(context.id, reason: "Test cancellation")

        // Verify cancellation was sent (server should have received it)
        #expect(await eventually { await received.isSet })

        await client.disconnect()
        await server.stop()
    }

    @Test("Cancelling connect does not cancel initialize on the wire")
    func testCancelledConnectSendsNoCancellation() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let connecting = Task { try await client.connect(transport: transport) }
        try await transport.waitForSentMessages()
        connecting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await connecting.value }
        try await Task.sleep(for: .milliseconds(100))
        let methods = await transport.sentData.compactMap {
            (try? JSONDecoder().decode(Value.self, from: $0))?.objectValue?["method"]?.stringValue
        }
        #expect(methods == [Initialize.name])
        await client.disconnect()
    }

    @Test("A notifications/cancelled naming a pending request fails it with CancellationError")
    func testClientReceivesCancellation() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        try await connectAnsweringInitialize(client, over: transport)

        let pingRequest = Ping.request()
        let context = try await client.send(pingRequest)
        // Initialize + Initialized notification + Ping
        try await transport.waitForSentMessages(count: 3)

        // The peer cancels the request: the client stops waiting for it.
        try await transport.queue(
            notification: CancelledNotification.message(
                .init(requestID: pingRequest.id, reason: "Server cancelled")))

        let result = await outcome(within: .seconds(30)) { try await context.value }
        #expect(result.error is CancellationError, "got \(result)")

        await client.disconnect()
    }

    @Test("RequestHandle structure")
    func testRequestHandleStructure() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init()
        )

        // Start server and connect client
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Create a request with send
        let pingRequest = Ping.request()
        let context: RequestHandle<Ping.Result> = try await client.send(pingRequest)

        // Verify the handle has the correct id
        #expect(context.id == pingRequest.id)

        // Await the result through the handle
        let result = try await context.value
        #expect(result == Ping.Result())

        await client.disconnect()
        await server.stop()
    }

    @Test("callTool with RequestHandle overload")
    func testCallToolWithRequestHandle() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(tools: .init())
        )

        // Register a tool handler
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "testTool", description: "A test tool", inputSchema: .object([:]))])
        }

        await server.setHandler(for: CallTool.self) { params, _ in
            return .init(content: [.text("Result for \(params.name)")], isError: false)
        }

        // Start server and connect client
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Use the callTool overload that returns RequestHandle (non-async version)
        let context = try await client.startToolCall(name: "testTool", arguments: ["test": "value"])

        // Verify we got a handle
        #expect(context.id != ID(stringLiteral: ""))

        // Get the result
        let result = try await context.value
        #expect(result.content == [.text("Result for testTool")])
        #expect(result.isError == false)

        await client.disconnect()
        await server.stop()
    }

    @Test("Cancel callTool using RequestHandle overload")
    func testCancelCallToolWithRequestHandle() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init(tools: .init())
        )

        // Register a tool handler that takes time
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "slowTool", description: "A slow tool", inputSchema: .object([:]))])
        }

        let started = Flag()
        await server.setHandler(for: CallTool.self) { params, _ in
            await started.set()
            try await Task.sleep(for: .seconds(5))
            return .init(content: [.text("Should not reach here")], isError: false)
        }

        // Start server and connect client
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Use the callTool overload that returns RequestHandle (non-async version)
        let context = try await client.startToolCall(name: "slowTool", arguments: [:])

        // Cancel once the tool is running
        #expect(await eventually { await started.isSet })
        try await client.cancelRequest(context.id, reason: "Test timeout")

        // Try to get result - should throw CancellationError
        do {
            _ = try await context.value
            Issue.record("Expected CancellationError but request succeeded")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError but got: \(error)")
        }

        await client.disconnect()
        await server.stop()
    }

    @Test("CancelledNotification prevents response")
    func testCancellationPreventsResponse() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        let server = Server(
            info: .init(name: "TestServer", version: "1.0"),
            capabilities: .init()
        )

        // Start server and connect client
        try await server.start(transport: serverTransport)

        // Register a slow handler (must be after start to override default)
        let started = Flag()
        await server.setHandler(for: Ping.self) { _, _ in
            await started.set()
            try await Task.sleep(for: .seconds(10))
            return .init()
        }
        _ = try await client.connect(transport: clientTransport)

        // Send a ping request
        let pingRequest = Ping.request()
        let context = try await client.send(pingRequest)

        // Cancel the request while it's being awaited
        #expect(await eventually { await started.isSet })
        try await client.cancelRequest(context.id, reason: "Test cancellation")

        // Try to get result - should throw CancellationError (proving no response was sent)
        do {
            _ = try await context.value
            Issue.record("Expected CancellationError but request succeeded")
        } catch is CancellationError {
            // Expected - this proves the server didn't send a response
        } catch {
            Issue.record("Expected CancellationError but got: \(error)")
        }

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "A cancellation that arrives before the handler is registered cancels it",
        .timeLimit(.minutes(2)))
    func testCancellationBeforeHandlerRegistration() async throws {
        let transport = GatedContextTransport(gating: .string("call-1"))
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            CallTool.Result(content: [.text("ran", annotations: nil, meta: nil)])
        }
        try await server.start(transport: transport)
        // Registered after the server's own handler, so it runs after it.
        await server.addNotificationHandler(for: CancelledNotification.self) { _ in
            transport.note("cancellation handled")
        }

        var events = transport.events.makeAsyncIterator()
        let encoder = JSONEncoder()
        await transport.deliver(
            try encoder.encode(CallTool.request(.init(name: "t"), id: .string("call-1"))))
        while let event = await events.next(), event != "context call-1" {}

        // The handler task is not registered while its context lookup waits.
        await transport.deliver(
            try encoder.encode(CancelledNotification.message(.init(requestID: .string("call-1")))))
        while let event = await events.next(), event != "cancellation handled" {}
        await transport.release()

        var outcome: String?
        while let event = await events.next() {
            if event.hasPrefix("sent ") || event == "log Request cancelled" {
                outcome = event
                break
            }
        }
        #expect(outcome == "log Request cancelled")
        await server.stop()
    }

    @Test(
        "A cancellation for a batched request that has not started yet is kept",
        .timeLimit(.minutes(2)))
    func testCancellationOfQueuedBatchRequest() async throws {
        let transport = GatedContextTransport(gating: .string("b"))
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.ran(params.name)
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        try await server.start(transport: transport)
        await server.addNotificationHandler(for: CancelledNotification.self) { _ in
            transport.note("cancellation handled")
        }

        var events = transport.events.makeAsyncIterator()
        await transport.deliver(
            Data(
                #"[{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"first"}},{"jsonrpc":"2.0","id":"b","method":"tools/call","params":{"name":"second"}}]"#
                    .utf8))
        // "b" is admitted into startingRequests and paused before its handler task registers.
        while let event = await events.next(), event != "context b" {}
        await transport.deliver(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b"}}"#.utf8))
        while let event = await events.next(), event != "cancellation handled" {}
        await transport.release()

        var batch: Value?
        while let event = await events.next() {
            guard event.hasPrefix("sent ") else { continue }
            let payload = Data(event.dropFirst("sent ".count).utf8)
            if let value = try? JSONDecoder().decode(Value.self, from: payload), value.arrayValue != nil {
                batch = value
                break
            }
        }
        let ids = batch?.arrayValue?.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == ["a"])
        #expect(await gate.names == ["first"])
        await server.stop()
    }

    /// A raw peer, initialized at 2025-11-25, of `server` started on an
    /// in-memory pair.
    private func connect(_ server: Server) async throws -> RawPeer {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()
        return peer
    }

    /// A `tools/call` request for the tool `name`, at 2026-07-28 when `stateless`.
    private func call(_ id: String, _ name: String, stateless: Bool = false) -> String {
        let meta =
            stateless
            ? #","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
            : ""
        return #"{"jsonrpc":"2.0","id":"\#(id)","method":"tools/call","params":{"name":"\#(name)"\#(meta)}}"#
    }

    @Test(
        "A request whose id is in flight is refused with -32600, and the first is answered",
        .timeLimit(.minutes(2)), arguments: [false, true])
    func testDuplicateInFlightIDIsRefused(stateless: Bool) async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let gate = BatchGate()
        defer { Task { await gate.open() } }
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.ran(params.name)
            await gate.waitUntilOpen()
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "first", stateless: stateless))
        #expect(await eventually { await gate.names == ["first"] })
        try await peer.send(call("x", "second", stateless: stateless))
        // Error replies are sent off the receive loop, so wait for the refusal
        // directly before synchronizing with a ping.
        let refusal = await peer.first { $0.objectValue?["id"] == "x" }
        try await peer.sync("after-duplicate")
        let refusals = await peer.received.filter { $0.objectValue?["id"] == "x" }
        #expect(refusals.count == 1)
        let error = refusal?.objectValue?["error"]?.objectValue
        #expect(error?["code"] == -32600)
        #expect(error?["message"]?.stringValue?.contains("A request with id x is already in progress") == true)
        #expect(await gate.names == ["first"])

        await gate.open()
        let answered = await peer.first { $0.objectValue?["id"] == "x" && $0.objectValue?["result"] != nil }
        let content = answered?.objectValue?["result"]?.objectValue?["content"]?.arrayValue
        #expect(content?.first?.objectValue?["text"] == "first")
        try await peer.sync("after-answer")
        #expect(await peer.received.filter { $0.objectValue?["id"] == "x" }.count == 2)
        await peer.stop()
        await server.stop()
    }

    @Test(
        "A refusal of an id in flight that cannot be sent is logged, and the next message is handled",
        .timeLimit(.minutes(2)))
    func testFailedRefusalIsLogged() async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let gate = BatchGate()
        defer { Task { await gate.open() } }
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.ran(params.name)
            await gate.waitUntilOpen()
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        let transport = ControlledSendTransport(failing: { $0.contains("already in progress") })
        try await server.start(transport: transport)
        var events = transport.events.makeAsyncIterator()

        await transport.deliver(call("x", "first"))
        #expect(await eventually { await gate.names == ["first"] })
        await transport.deliver(call("x", "second"))
        await transport.deliver(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#)

        // Error replies are sent off the receive loop, so the failed refusal
        // and the subsequent ping reply may finish in either order.
        var sawPing = false
        var sawFailed = false
        var sawLogged = false
        while let event = await events.next() {
            if event.hasPrefix("sent "), event.contains(#""id":"after""#) { sawPing = true }
            if event.hasPrefix("failed "), event.contains("already in progress") { sawFailed = true }
            if event == "log Failed to send error response" { sawLogged = true }
            if sawPing && sawFailed && sawLogged { break }
        }
        #expect(sawFailed)
        #expect(sawLogged)
        #expect(await gate.names == ["first"])
        await gate.open()
        await server.stop()
    }

    @Test(
        "A request may reuse an id once its response is sent, while the server still sends it",
        .timeLimit(.minutes(2)),
        arguments: [
            // Answered by its handler.
            #"{"jsonrpc":"2.0","id":"x","method":"ping"}"#,
            // Refused before a handler runs.
            #"{"jsonrpc":"2.0","id":"x","method":"unknown/method"}"#,
            // A listen stream refused before it opens: no teardown follows.
            #"{"jsonrpc":"2.0","id":"x","method":"subscriptions/listen","params":{"notifications":{}}}"#,
        ])
    func testIDIsFreeOnceItsResponseIsSent(first: String) async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"))
        // The first reply for "x" reaches the client, and the server's send
        // of it does not return until the reuse was handled.
        let transport = ControlledSendTransport(holdingFirst: { $0.contains(#""id":"x""#) })
        try await server.start(transport: transport)
        var events = transport.events.makeAsyncIterator()

        await transport.deliver(first)
        while let event = await events.next(), !(event.hasPrefix("sent ") && event.contains(#""id":"x""#)) {}
        await transport.deliver(#"{"jsonrpc":"2.0","id":"x","method":"ping"}"#)

        var reply: Value?
        while let event = await events.next() {
            guard event.hasPrefix("sent "), event.contains(#""id":"x""#) else { continue }
            reply = try JSONDecoder().decode(Value.self, from: Data(event.dropFirst("sent ".count).utf8))
            break
        }
        #expect(reply?.objectValue?["error"] == nil)
        #expect(reply?.objectValue?["result"] != nil)
        await transport.release()
        await server.stop()
    }

    @Test(
        "Cancelling a request after a duplicate of its id was refused cancels its handler",
        .timeLimit(.minutes(2)))
    func testCancellationAfterRefusedDuplicate() async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let started = BatchGate()
        let cancelled = BatchGate()
        await server.setHandler(for: CallTool.self) { params, _ in
            await started.ran(params.name)
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.ran(params.name)
                throw error
            }
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "first"))
        #expect(await eventually { await started.names == ["first"] })
        try await peer.send(call("x", "second"))
        #expect(await peer.first { $0.objectValue?["id"] == "x" } != nil)
        try await peer.sync("after-duplicate")
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"x"}}"#)
        #expect(await eventually { await cancelled.names == ["first"] })
        try await peer.sync("after-cancel")
        // Only the refusal: the cancelled request is not answered.
        let replies = await peer.received.filter { $0.objectValue?["id"] == "x" }
        #expect(replies.count == 1)
        #expect(replies.first?.objectValue?["error"]?.objectValue?["code"] == -32600)
        #expect(await started.names == ["first"])
        await peer.stop()
        await server.stop()
    }

    @Test(
        "A batched request whose id is in flight or repeated in the batch is refused with -32600",
        .timeLimit(.minutes(2)))
    func testDuplicateIDsInBatchAreRefused() async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let gate = BatchGate()
        defer { Task { await gate.open() } }
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.ran(params.name)
            if params.name == "first" {
                await gate.waitUntilOpen()
            }
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "first"))
        #expect(await eventually { await gate.names == ["first"] })
        try await peer.send("[\(call("x", "in-flight")),\(call("y", "other")),\(call("y", "repeated"))]")
        let batch = try #require(await peer.first { $0.arrayValue != nil }?.arrayValue)
        let replies = batch.map { reply in
            let object = reply.objectValue
            return "\(object?["id"]?.stringValue ?? "-") \(object?["error"]?.objectValue?["code"]?.intValue ?? 0)"
        }
        #expect(replies == ["x -32600", "y 0", "y -32600"])
        #expect(await gate.names == ["first", "other"])

        await gate.open()
        let answered = await peer.first { $0.objectValue?["id"] == "x" && $0.objectValue?["result"] != nil }
        #expect(answered != nil)
        await peer.stop()
        await server.stop()
    }

    @Test(
        "A handler that returns after its request was cancelled sends no response",
        .timeLimit(.minutes(2)))
    func testSwallowedCancellationSendsNoResponse() async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let started = Flag()
        let swallowed = Flag()
        await server.setHandler(for: CallTool.self) { params, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                // Returns a result although it was cancelled.
                await swallowed.set()
            }
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "swallow"))
        #expect(await eventually { await started.isSet })
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"x"}}"#)
        #expect(await eventually { await swallowed.isSet })
        // The handler's result would be sent before the answer to this ping.
        try await peer.sync("after-cancel")
        #expect(await peer.received.contains { $0.objectValue?["id"] == "x" } == false)
        await peer.stop()
        await server.stop()
    }

    @Test(
        "A batched handler that returns after its request was cancelled adds no reply",
        .timeLimit(.minutes(2)))
    func testSwallowedCancellationInBatchAddsNoReply() async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.ran(params.name)
            if params.name == "swallow" {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    // Returns a result although it was cancelled.
                }
            }
            return CallTool.Result(content: [.text(params.name, annotations: nil, meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send("[\(call("a", "swallow")),\(call("b", "other"))]")
        #expect(await eventually { await gate.names.contains("swallow") })
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"a"}}"#)

        let batch = await peer.first { $0.arrayValue != nil }
        let ids = batch?.arrayValue?.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == ["b"])
        await peer.stop()
        await server.stop()
    }

    @Test(
        "A request that reuses the id of a cancelled request still running can be cancelled",
        .timeLimit(.minutes(2)))
    func testReusedIDOfCancelledRequestCanBeCancelled() async throws {
        let server = Server(info: .init(name: "TestServer", version: "1.0"), capabilities: .init(tools: .init()))
        let gate = BatchGate()
        defer { Task { await gate.open() } }
        let cancelled = BatchGate()
        let firstReturned = Flag()
        await server.setHandler(for: CallTool.self) { params, _ in
            await gate.ran(params.name)
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.ran(params.name)
                if params.name == "first" {
                    // Keeps running after its cancellation until the gate opens.
                    await gate.waitUntilOpen()
                    await firstReturned.set()
                    return CallTool.Result(content: [])
                }
                throw error
            }
            return CallTool.Result(content: [])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "first"))
        #expect(await eventually { await gate.names == ["first"] })
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"x"}}"#)
        #expect(await eventually { await cancelled.names == ["first"] })

        // The client may use the id again: the request is no longer in flight.
        try await peer.send(call("x", "second"))
        #expect(await eventually { await gate.names == ["first", "second"] })
        // The first request ends; its cleanup leaves the second's entry.
        await gate.open()
        #expect(await eventually { await firstReturned.isSet })
        try await peer.sync("after-first")
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"x"}}"#)
        #expect(await eventually { await cancelled.names == ["first", "second"] })
        try await peer.sync("after-second")
        #expect(await peer.received.contains { $0.objectValue?["id"] == "x" } == false)
        await peer.stop()
        await server.stop()
    }

    @Test(
        "Withdrawal sends notifications/cancelled before the awaiting handler resumes",
        .timeLimit(.minutes(1)))
    func testWithdrawalSendsBeforeHandlerResumes() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CancelledNotification.name)
        defer { Task { await gated.release() } }

        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let elicitationStarted = Flag()
        let handlerResumed = Flag()
        let heldTask = TaskHolder<CreateElicitation.Result>()
        await server.setHandler(for: CallTool.self) { _, context in
            let elicitation = Task {
                try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            }
            await heldTask.hold(elicitation)
            _ = try? await elicitation.value
            await handlerResumed.set()
            return CallTool.Result(content: [])
        }

        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        await client.setElicitationHandler { _, _ in
            await elicitationStarted.set()
            try await Task.sleep(for: .seconds(60))
            return CreateElicitation.Result(action: .decline)
        }

        try await server.start(transport: gated)
        try await client.connect(transport: clientTransport)

        let callContext = try await client.send(CallTool.request(.init(name: "confirm")))
        try #require(await eventually {
            guard await elicitationStarted.isSet else { return false }
            return await heldTask.isHeld
        })

        await heldTask.cancel()
        try #require(await eventually { await gated.isHeld })

        // Round-trip a ping while notifications/cancelled is held at the gate:
        // the handler must not resume and send the parent response yet.
        try await client.ping()
        #expect(await !handlerResumed.isSet)
        let callID = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(callContext.id))
        #expect(await !gated.hasResponse(forID: callID))

        await gated.release()
        _ = try await callContext.value
        #expect(await handlerResumed.isSet)

        let cancelIndex = try #require(await gated.firstIndex(method: CancelledNotification.name))
        let responseIndex = try #require(await gated.firstResponseIndex(forID: callID))
        #expect(cancelIndex < responseIndex)

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "Cancelling during an in-flight request send waits until the send finishes before sending notifications/cancelled",
        .timeLimit(.minutes(1)))
    func testWithdrawalWaitsForInFlightRequestSend() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(info: .init(name: "s", version: "1"))
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        await client.setElicitationHandler { _, _ in
            try await Task.sleep(for: .seconds(60))
            return CreateElicitation.Result(action: .decline)
        }

        try await server.start(transport: gated)
        try await client.connect(transport: clientTransport)

        let elicitation = Task {
            try await server.requestElicitation(message: "Confirm?", requestedSchema: .init())
        }
        try #require(await eventually { await gated.isHeld })

        elicitation.cancel()
        try #require(await eventually { await server.pendingWithdrawalCount == 1 })
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        await gated.release()
        let result = await outcome(within: .seconds(10)) { try await elicitation.value }
        #expect(result.error is CancellationError, "got \(result)")
        try #require(await eventually { await server.inFlightSendCount == 0 })

        let requestIndex = try #require(await gated.firstIndex(method: CreateElicitation.name))
        let cancelIndex = try #require(await gated.firstIndex(method: CancelledNotification.name))
        #expect(requestIndex < cancelIndex)

        let requestID = try #require(await gated.forwarded[requestIndex].objectValue?["id"])
        let cancelledID = await gated.forwarded[cancelIndex].objectValue?["params"]?.objectValue?["requestId"]
        #expect(cancelledID == requestID)

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "Cancelling during a failing in-flight request send sends no notifications/cancelled",
        .timeLimit(.minutes(1)))
    func testWithdrawalSkippedWhenInFlightRequestSendFails() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(info: .init(name: "s", version: "1"))
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)

        try await server.start(transport: gated)
        try await client.connect(transport: clientTransport)

        let elicitation = Task {
            try await server.requestElicitation(message: "Confirm?", requestedSchema: .init())
        }
        try #require(await eventually { await gated.isHeld })

        elicitation.cancel()
        try #require(await eventually { await server.pendingWithdrawalCount == 1 })
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        await gated.release(throwing: MCPError.connectionClosed)
        let result = await outcome(within: .seconds(10)) { try await elicitation.value }
        #expect(result.error is CancellationError, "got \(result)")
        try #require(await eventually { await server.inFlightSendCount == 0 })
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "Server.stop() during a withdrawn in-flight send resumes the caller once and sends no cancellation",
        .timeLimit(.minutes(1)))
    func testStopDuringWithdrawnInFlightSend() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(info: .init(name: "s", version: "1"))
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)

        try await server.start(transport: gated)
        try await client.connect(transport: clientTransport)

        let elicitation = Task {
            try await server.requestElicitation(message: "Confirm?", requestedSchema: .init())
        }
        try #require(await eventually { await gated.isHeld })

        elicitation.cancel()
        try #require(await eventually { await server.pendingWithdrawalCount == 1 })

        await server.stop()
        let result = await outcome(within: .seconds(10)) { try await elicitation.value }
        #expect(result.error is CancellationError, "got \(result)")

        // Releasing the stuck send after stop() must neither send a cancellation nor double-resume.
        await gated.release()
        try #require(await eventually { await gated.completedGatedSendCount == 1 })
        try #require(await eventually { await server.inFlightSendCount == 0 })
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        await client.disconnect()
    }

    @Test(
        "Cancelling between Server.send and registration never sends the request or a cancellation",
        .timeLimit(.minutes(1)))
    func testCancellationBetweenSendAndRegistrationSendsNothing() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let recorder = RecordingTransport(serverTransport)
        let server = Server(info: .init(name: "s", version: "1"))
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)

        let registrationGate = AsyncGate()
        defer { Task { await registrationGate.release() } }
        await server.setBeforeRegisteringOutgoingRequest {
            await registrationGate.wait()
        }

        try await server.start(transport: recorder)
        try await client.connect(transport: clientTransport)

        let elicitation = Task {
            try await server.requestElicitation(message: "Confirm?", requestedSchema: .init())
        }
        // The task passed Task.checkCancellation(), called send(_:), inserted .unsent,
        // and paused just before registering in pendingRequests.
        try #require(await eventually { await registrationGate.isWaiting })
        #expect(await server.unsentRequestCount == 1)

        elicitation.cancel()
        try #require(await eventually { await server.unsentRequestCount == 0 })

        await registrationGate.release()
        let result = await outcome(within: .seconds(10)) { try await elicitation.value }
        #expect(result.error is CancellationError, "got \(result)")
        try #require(await eventually { await server.inFlightSendCount == 0 })

        let methods = await recorder.methods
        #expect(!methods.contains(CreateElicitation.name))
        #expect(!methods.contains(CancelledNotification.name))

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "Cancelling after the client has already answered returns the answer and sends no cancellation",
        .timeLimit(.minutes(1)))
    func testCancellationAfterClientAnsweredReturnsAnswerWithoutWithdrawal() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let recorder = RecordingTransport(serverTransport)
        let server = Server(info: .init(name: "s", version: "1"))
        let client = Client(
            info: .init(name: "c", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let expected = CreateElicitation.Result(action: .accept, content: ["ok": .bool(true)])
        await client.setElicitationHandler { _, _ in expected }

        try await server.start(transport: recorder)
        try await client.connect(transport: clientTransport)

        let request = CreateElicitation.request(.form(.init(message: "Confirm?", requestedSchema: .init())))
        let requestTask = try await server.send(request)
        // Wait until the client has already answered and resolved requestTask.
        let initialAnswer = try await requestTask.value
        #expect(initialAnswer == expected)

        // Now await the already-answered task from a cancelled task so onCancel invokes withdraw.
        let beforeWithdrawals = await server.completedWithdrawalCount
        let cancelledWait = Task<CreateElicitation.Result, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await server.result(
                of: requestTask, withdrawing: request.id, relatedTo: nil, reason: "Too late")
        }
        let result = try await cancelledWait.value
        #expect(result == expected)
        try #require(await eventually { await server.completedWithdrawalCount > beforeWithdrawals })

        let methods = await recorder.methods
        #expect(methods.contains(CreateElicitation.name))
        #expect(!methods.contains(CancelledNotification.name))

        await client.disconnect()
        await server.stop()
    }

    @Test("connectAnsweringInitialize surfaces responder errors and avoids disconnecting on cancel")
    func testConnectAnsweringInitializeErrorHandling() async throws {
        // 1. When client.connect fails early, answer is cancelled without issuing a duplicate disconnect.
        let failingTransport = MockTransport()
        await failingTransport.setFailConnect(true)
        let handshakeClient = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        await #expect(throws: MCPError.self) {
            try await connectAnsweringInitialize(handshakeClient, over: failingTransport)
        }
        #expect(await failingTransport.disconnectCount == 1)

        // 2. When the responder fails first (invalid first sent message fails decoding),
        //    the underlying DecodingError is surfaced instead of MCPError.connectionClosed.
        let badTransport = MockTransport()
        try await badTransport.send(Data("not-json".utf8), options: .init())
        let badClient = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        do {
            try await connectAnsweringInitialize(badClient, over: badTransport)
            Issue.record("Expected responder DecodingError")
        } catch is DecodingError {
            // Expected: surfaced from answer instead of being masked by connectionClosed.
        }
        await badClient.disconnect()

        // 3. When the caller cancels while initialize is pending, connectAnsweringInitialize
        //    throws CancellationError and the cancelled responder does not add a second disconnect.
        let cancelTransport = MockTransport()
        await cancelTransport.setPauseSend(true)
        let cancelClient = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let connectTask = Task {
            try await connectAnsweringInitialize(cancelClient, over: cancelTransport)
        }
        try #require(await eventually { await cancelTransport.isSendPaused })
        connectTask.cancel()
        let cancelResult = await outcome(within: .seconds(5)) { try await connectTask.value }
        #expect(cancelResult.error is CancellationError, "got \(cancelResult)")
        // Only Client.connect's own cleanup disconnects once; the cancelled answer task does not.
        #expect(await cancelTransport.disconnectCount == 1)
    }

    @Test(
        "A stale failed send from a stopped run does not fail a restarted run's request with the same ID",
        .timeLimit(.minutes(1)))
    func testStaleFailedSendAfterRestartDoesNotFailNewRunRequest() async throws {
        let server = Server(info: .init(name: "s", version: "1"))
        let reusedID: ID = .string("reused-id")

        // Run 1: pause the send on gated1, then stop() the server.
        let (clientTransport1, serverTransport1) = InMemoryTransport.makePair()
        let gated1 = GatedSendTransport(serverTransport1, gatingMethod: CreateElicitation.name)
        defer { Task { await gated1.release() } }
        let client1 = Client(
            info: .init(name: "c1", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        try await server.start(transport: gated1)
        try await client1.connect(transport: clientTransport1)

        let request1 = CreateElicitation.request(
            .form(.init(message: "Run 1", requestedSchema: .init())), id: reusedID)
        let task1 = try await server.send(request1)
        try #require(await eventually { await gated1.isHeld })

        await server.stop()
        let result1 = await outcome(within: .seconds(10)) { try await task1.value }
        #expect(result1.mcpError == .connectionClosed)
        await client1.disconnect()

        // Run 2: restart the same server and send a new request reusing the same ID.
        let (clientTransport2, serverTransport2) = InMemoryTransport.makePair()
        let client2 = Client(
            info: .init(name: "c2", version: "1"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let run2Started = Flag()
        let answerGate = AsyncGate()
        defer { Task { await answerGate.release() } }
        let expected = CreateElicitation.Result(action: .accept, content: ["run": .int(2)])
        await client2.setElicitationHandler { _, _ in
            await run2Started.set()
            await answerGate.wait()
            return expected
        }
        try await server.start(transport: serverTransport2)
        try await client2.connect(transport: clientTransport2)

        let request2 = CreateElicitation.request(
            .form(.init(message: "Run 2", requestedSchema: .init())), id: reusedID)
        let task2 = try await server.send(request2)
        try #require(await eventually { await run2Started.isSet })

        // Now fail the stale run-1 send: it must not remove or fail run 2's pending request.
        await gated1.release(throwing: MCPError.connectionClosed)
        try #require(await eventually { await gated1.completedGatedSendCount == 1 })
        try #require(await eventually { await server.inFlightSendCount == 0 })

        await answerGate.release()
        let result2 = try await task2.value
        #expect(result2 == expected)

        await client2.disconnect()
        await server.stop()
    }

    @Test("RequestHandle.cancel(reason:) sends notifications/cancelled with reason at 2025-11-25, and cancelling one waiter cancels all waiters")
    func testRequestHandleCancelReasonAndSharedWaiters() async throws {
        // 1. handle.cancel(reason:) sends notifications/cancelled with exact reason at 2025-11-25.
        do {
            let (clientEnd, serverEnd) = InMemoryTransport.makePair()
            let recorder = GatedSendTransport(clientEnd, gatingMethods: [])
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            let started = Flag()
            await server.setHandler(for: CallTool.self) { _, _ in
                await started.set()
                try await Task.sleep(for: .seconds(60))
                return .init(content: [])
            }
            try await server.start(transport: serverEnd)
            defer { Task { await server.stop() } }

            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            _ = try await client.connect(transport: recorder)
            defer { Task { await client.disconnect() } }

            let handle = try await client.startToolCall(name: "slow")
            #expect(await eventually { await started.isSet })

            await handle.cancel(reason: "User stopped")
            await #expect(throws: CancellationError.self) { _ = try await handle.value }

            #expect(await eventually {
                let sent = await recorder.forwarded
                return sent.contains { $0.objectValue?["method"] == .string(CancelledNotification.name) }
            })
            let cancelledMsg = try #require(
                await recorder.forwarded.last { $0.objectValue?["method"] == .string(CancelledNotification.name) }
            )
            let expectedIDJSON = String(decoding: try JSONEncoder().encode(handle.id), as: UTF8.self)
            expectWire(
                cancelledMsg,
                matches: try wireJSON(
                    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(expectedIDJSON),"reason":"User stopped"}}"#
                )
            )
        }

        // 2. Cancelling one waiter of handle.value cancels the request and gives CancellationError to a second waiter.
        do {
            let (clientEnd, serverEnd) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            let started = Flag()
            let serverCancelled = Flag()
            await server.setHandler(for: CallTool.self) { _, _ in
                await started.set()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch is CancellationError {
                    await serverCancelled.set()
                    throw CancellationError()
                }
                return .init(content: [])
            }
            try await server.start(transport: serverEnd)
            defer { Task { await server.stop() } }

            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            _ = try await client.connect(transport: clientEnd)
            defer { Task { await client.disconnect() } }

            let handle = try await client.startToolCall(name: "slow")
            #expect(await eventually { await started.isSet })

            let waiter1 = Task { try await handle.value }
            let waiter2 = Task { try await handle.value }
            waiter1.cancel()

            await #expect(throws: CancellationError.self) { _ = try await waiter1.value }
            await #expect(throws: CancellationError.self) { _ = try await waiter2.value }
            #expect(await eventually { await serverCancelled.isSet })
        }
    }

    @Test("Cancelling a callTool caller cancels the request on the server")
    func testCancellingCallToolCancelsRequest() async throws {
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let started = Flag()
        let serverCancelled = Flag()
        await server.setHandler(for: CallTool.self) { _, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch is CancellationError {
                await serverCancelled.set()
                throw CancellationError()
            }
            return .init(content: [])
        }
        try await server.start(transport: serverEnd)
        defer { Task { await server.stop() } }

        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        _ = try await client.connect(transport: clientEnd)
        defer { Task { await client.disconnect() } }

        let task = Task { try await client.callTool(name: "slow") }
        #expect(await eventually { await started.isSet })
        task.cancel()

        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await eventually { await serverCancelled.isSet })
    }

    @Test("At 2026-07-28, cancelling handle.value abandons the transport stream instead of sending notifications/cancelled")
    func testCancellingSendValueAt2026AbandonsStream() async throws {
        actor AbandoningTransport: TransportWrapper {
            nonisolated let wrapped: any Transport
            private(set) var abandonedIDs: [ID] = []
            private(set) var sentMethods: [String] = []

            init(_ wrapped: any Transport) { self.wrapped = wrapped }

            func send(_ data: Data, options: TransportSendOptions) async throws {
                if let value = try? JSONDecoder().decode(Value.self, from: data),
                    let method = value.objectValue?["method"]?.stringValue
                {
                    sentMethods.append(method)
                }
                try await wrapped.send(data, options: options)
            }

            func abandonRequest(_ id: ID) async -> Bool {
                abandonedIDs.append(id)
                return true
            }
        }

        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let transport = AbandoningTransport(clientEnd)
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        let started = Flag()
        await server.setHandler(for: CallTool.self) { _, _ in
            await started.set()
            try await Task.sleep(for: .seconds(60))
            return .init(content: [])
        }
        try await server.start(transport: serverEnd)
        defer { Task { await server.stop() } }

        let client = Client(
            info: .init(name: "c", version: "1"),
            configuration: .init(discoveryTimeout: nil))
        _ = try await client.connect(transport: transport)
        defer { Task { await client.disconnect() } }

        let handle = try await client.startToolCall(name: "slow")
        #expect(await eventually { await started.isSet })

        let waiter = Task { try await handle.value }
        waiter.cancel()

        await #expect(throws: CancellationError.self) { _ = try await waiter.value }
        #expect(await eventually { await transport.abandonedIDs == [handle.id] })
        #expect(await !transport.sentMethods.contains(CancelledNotification.name))
    }
}

private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false
    private(set) var isWaiting = false

    func wait() async {
        guard !isReleased else { return }
        isWaiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}

private actor TaskHolder<T: Sendable> {
    private var task: Task<T, Error>?
    func hold(_ task: Task<T, Error>) { self.task = task }
    var isHeld: Bool { task != nil }
    func cancel() { task?.cancel() }
}

/// Wraps a transport and pauses the first outgoing send for each method in
/// `gatingMethods` before forwarding it to `wrapped`, until `release` is
/// called. Records every message and its `TransportSendOptions` forwarded to
/// `wrapped`, in order.
actor GatedSendTransport: TransportWrapper {
    private struct GateState {
        var armed = true
        var continuation: CheckedContinuation<Void, any Swift.Error>?
        var releasedResult: Result<Void, any Swift.Error>?
        var isHeld: Bool { continuation != nil }
    }

    nonisolated let wrapped: any Transport
    private var gates: [String: GateState]
    private(set) var completedGatedSendCount = 0
    private(set) var forwarded: [Value] = []
    private(set) var forwardedOptions: [TransportSendOptions] = []

    init(_ wrapped: any Transport, gatingMethod: String) {
        self.wrapped = wrapped
        self.gates = [gatingMethod: GateState()]
    }

    init(_ wrapped: any Transport, gatingMethods: [String]) {
        self.wrapped = wrapped
        self.gates = Dictionary(uniqueKeysWithValues: gatingMethods.map { ($0, GateState()) })
    }

    var isHeld: Bool { gates.values.contains { $0.isHeld } }

    func isHeld(method: String) -> Bool { gates[method]?.isHeld == true }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let value = try? JSONDecoder().decode(Value.self, from: data)
        let method = value?.objectValue?["method"]?.stringValue
        if let method, var state = gates[method], state.armed {
            state.armed = false
            gates[method] = state
            defer { completedGatedSendCount += 1 }
            if let result = state.releasedResult {
                try result.get()
            } else {
                try await withCheckedThrowingContinuation { continuation in
                    gates[method]?.continuation = continuation
                }
            }
            if let value {
                forwarded.append(value)
                forwardedOptions.append(options)
            }
            try await wrapped.send(data, options: options)
            return
        }
        if let value {
            forwarded.append(value)
            forwardedOptions.append(options)
        }
        try await wrapped.send(data, options: options)
    }

    func release(method: String, throwing error: (any Swift.Error)? = nil) {
        let result: Result<Void, any Swift.Error> = error.map { .failure($0) } ?? .success(())
        guard var state = gates[method] else { return }
        state.releasedResult = result
        let continuation = state.continuation
        state.continuation = nil
        gates[method] = state
        continuation?.resume(with: result)
    }

    func release(throwing error: (any Swift.Error)? = nil) {
        for method in Array(gates.keys) {
            release(method: method, throwing: error)
        }
    }

    var forwardedMethods: [String] {
        forwarded.map { $0.objectValue?["method"]?.stringValue ?? ($0.objectValue?["result"] != nil ? "result" : "?") }
    }

    func firstIndex(method: String) -> Int? {
        forwarded.firstIndex { $0.objectValue?["method"]?.stringValue == method }
    }

    func options(forMethod method: String) -> TransportSendOptions? {
        firstIndex(method: method).map { forwardedOptions[$0] }
    }

    func firstResponseIndex(forID id: Value) -> Int? {
        forwarded.firstIndex { $0.objectValue?["id"] == id && $0.objectValue?["result"] != nil }
    }

    func hasResponse(forID id: Value) -> Bool {
        firstResponseIndex(forID: id) != nil
    }
}

private actor BatchGate {
    private(set) var isOpen = false
    private(set) var names: [String] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        isOpen = true
        let toResume = waiters
        waiters = []
        for waiter in toResume {
            waiter.resume()
        }
    }
    func waitUntilOpen() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func ran(_ name: String) { names.append(name) }
}

/// A transport whose HTTP context lookup for one request waits until the
/// test releases it. It reports the context lookup, every message the server
/// sends and every message the server logs as events.
private actor GatedContextTransport: Transport {
    nonisolated let logger: Logger
    nonisolated let events: AsyncStream<String>
    private nonisolated let eventSink: AsyncStream<String>.Continuation
    private let incoming: AsyncThrowingStream<Data, Swift.Error>
    private let incomingSink: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private let gatedID: ID
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false

    init(gating id: ID) {
        let (events, eventSink) = AsyncStream<String>.makeStream()
        self.events = events
        self.eventSink = eventSink
        logger = Logger(label: "mcp.test.gated") { _ in EventLogHandler(sink: eventSink) }
        (incoming, incomingSink) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        gatedID = id
    }

    func connect() async throws {}

    func disconnect() async {
        incomingSink.finish()
        release()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        eventSink.yield("sent " + String(decoding: data, as: UTF8.self))
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { incoming }

    func deliver(_ data: Data) { incomingSink.yield(data) }

    nonisolated func note(_ event: String) { eventSink.yield(event) }

    func release() {
        released = true
        gate?.resume()
        gate = nil
    }

    func httpRequest(for id: ID) async -> HTTPRequest? {
        guard id == gatedID, !released else { return nil }
        eventSink.yield("context \(id)")
        await withCheckedContinuation { gate = $0 }
        return nil
    }
}

/// A transport that reports every message the server sends, or fails to
/// send, and every message it logs as events. A send that `failing` matches
/// throws. The first send that `holdingFirst` matches is reported, as if it
/// reached the client, and then waits in `send` until the test releases it.
private actor ControlledSendTransport: Transport {
    nonisolated let logger: Logger
    nonisolated let events: AsyncStream<String>
    private nonisolated let eventSink: AsyncStream<String>.Continuation
    private let incoming: AsyncThrowingStream<Data, Swift.Error>
    private let incomingSink: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var holding: (@Sendable (String) -> Bool)?
    private let failing: @Sendable (String) -> Bool
    private var held: [CheckedContinuation<Void, Never>] = []
    private var released = false

    init(
        holdingFirst holding: (@Sendable (String) -> Bool)? = nil,
        failing: @escaping @Sendable (String) -> Bool = { _ in false }
    ) {
        let (events, eventSink) = AsyncStream<String>.makeStream()
        self.events = events
        self.eventSink = eventSink
        logger = Logger(label: "mcp.test.controlled-send") { _ in EventLogHandler(sink: eventSink) }
        (incoming, incomingSink) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.holding = holding
        self.failing = failing
    }

    func connect() async throws {}

    func disconnect() async {
        incomingSink.finish()
        release()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let message = String(decoding: data, as: UTF8.self)
        if failing(message) {
            eventSink.yield("failed " + message)
            throw MCPError.internalError("Send failed")
        }
        eventSink.yield("sent " + message)
        if !released, let holding, holding(message) {
            self.holding = nil
            await withCheckedContinuation { held.append($0) }
        }
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { incoming }

    func deliver(_ data: String) { incomingSink.yield(Data(data.utf8)) }

    func release() {
        released = true
        for send in held { send.resume() }
        held = []
    }
}

/// Reports each log message as a `log <message>` event.
private struct EventLogHandler: LogHandler {
    let sink: AsyncStream<String>.Continuation
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        sink.yield("log \(message)")
    }
}
