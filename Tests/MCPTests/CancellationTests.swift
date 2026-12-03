import Foundation
import Logging
import Testing

@testable import MCP

@Suite("Cancellation Tests")
struct CancellationTests {
    @Test("Client sends CancelledNotification")
    func testClientSendsCancellation() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init()
        )

        // Start server
        try await server.start(transport: serverTransport)

        let pingRequest = Ping.request()
        let received = Flag()
        await server.onNotification(CancelledNotification.self) { message in
            if message.params.requestId == pingRequest.id { await received.set() }
        }

        // Connect client
        _ = try await client.connect(transport: clientTransport)

        // Send a ping request
        let context = try await client.send(pingRequest)

        // Cancel the request
        try await client.cancelRequest(context.requestID, reason: "Test cancellation")

        // Verify cancellation was sent (server should have received it)
        #expect(await eventually { await received.isSet })

        await client.disconnect()
        await server.stop()
    }

    @Test("Cancelling connect does not cancel initialize on the wire")
    func testCancelledConnectSendsNoCancellation() async throws {
        let transport = MockTransport()
        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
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
        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
        try await connectAnsweringInitialize(client, over: transport)

        let pingRequest = Ping.request()
        let context = try await client.send(pingRequest)
        // Initialize + Initialized notification + Ping
        try await transport.waitForSentMessages(count: 3)

        // The peer cancels the request: the client stops waiting for it.
        try await transport.queue(
            notification: CancelledNotification.message(
                .init(requestId: pingRequest.id, reason: "Server cancelled")))

        let result = await outcome(within: .seconds(30)) { try await context.value }
        #expect(result.error is CancellationError, "got \(result)")

        await client.disconnect()
    }

    @Test("RequestContext structure")
    func testRequestContextStructure() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init()
        )

        // Start server and connect client
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Create a request with send
        let pingRequest = Ping.request()
        let context: RequestContext<Ping.Result> = try await client.send(pingRequest)

        // Verify the context has the correct requestID
        #expect(context.requestID == pingRequest.id)

        // Await the result through the context
        let result = try await context.value
        #expect(result == Empty())

        await client.disconnect()
        await server.stop()
    }

    @Test("callTool with RequestContext overload")
    func testCallToolWithRequestContext() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init(tools: .init())
        )

        // Register a tool handler
        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: [Tool(name: "testTool", description: "A test tool", inputSchema: .object([:]))])
        }

        await server.withMethodHandler(CallTool.self) { params in
            return .init(content: [.text(text: "Result for \(params.name)")], isError: false)
        }

        // Start server and connect client
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Use the callTool overload that returns RequestContext (non-async version)
        let context = try await client.startToolCall(name: "testTool", arguments: ["test": "value"])

        // Verify we got a context
        #expect(context.requestID != ID(stringLiteral: ""))

        // Get the result
        let result = try await context.value
        #expect(result.content == [.text(text: "Result for testTool")])
        #expect(result.isError == false)

        await client.disconnect()
        await server.stop()
    }

    @Test("Cancel callTool using RequestContext overload")
    func testCancelCallToolWithRequestContext() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init(tools: .init())
        )

        // Register a tool handler that takes time
        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: [Tool(name: "slowTool", description: "A slow tool", inputSchema: .object([:]))])
        }

        let started = Flag()
        await server.withMethodHandler(CallTool.self) { params in
            await started.set()
            try await Task.sleep(for: .seconds(5))
            return .init(content: [.text(text: "Should not reach here")], isError: false)
        }

        // Start server and connect client
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Use the callTool overload that returns RequestContext (non-async version)
        let context = try await client.startToolCall(name: "slowTool", arguments: [:])

        // Cancel once the tool is running
        #expect(await eventually { await started.isSet })
        try await client.cancelRequest(context.requestID, reason: "Test timeout")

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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init()
        )

        // Start server and connect client
        try await server.start(transport: serverTransport)

        // Register a slow handler (must be after start to override default)
        let started = Flag()
        await server.withMethodHandler(Ping.self) { _ in
            await started.set()
            try await Task.sleep(for: .seconds(10))
            return Empty()
        }
        _ = try await client.connect(transport: clientTransport)

        // Send a ping request
        let pingRequest = Ping.request()
        let context = try await client.send(pingRequest)

        // Cancel the request while it's being awaited
        #expect(await eventually { await started.isSet })
        try await client.cancelRequest(context.requestID, reason: "Test cancellation")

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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        await server.withMethodHandler(CallTool.self) { _ in
            CallTool.Result(content: [.text(text: "ran", annotations: nil, _meta: nil)])
        }
        try await server.start(transport: transport)
        // Registered after the server's own handler, so it runs after it.
        await server.onNotification(CancelledNotification.self) { _ in
            transport.note("cancellation handled")
        }

        var events = transport.events.makeAsyncIterator()
        let encoder = JSONEncoder()
        await transport.deliver(
            try encoder.encode(CallTool.request(id: .string("call-1"), .init(name: "t"))))
        while let event = await events.next(), event != "context call-1" {}

        // The handler task is not registered while its context lookup waits.
        await transport.deliver(
            try encoder.encode(CancelledNotification.message(.init(requestId: .string("call-1")))))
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.withMethodHandler(CallTool.self) { params in
            await gate.ran(params.name)
            if params.name == "first" {
                // The batch runs its items one after another: "second" waits for this.
                _ = await eventually { await gate.isOpen }
            }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
        }
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize()

        try await peer.send(
            #"[{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"first"}},{"jsonrpc":"2.0","id":"b","method":"tools/call","params":{"name":"second"}}]"#
        )
        #expect(await eventually { await !gate.names.isEmpty })
        try await peer.send(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b"}}"#)
        try await peer.sync("after-cancel")
        await gate.open()

        let batch = await peer.first { $0.arrayValue != nil }
        let ids = batch?.arrayValue?.compactMap { $0.objectValue?["id"]?.stringValue }
        #expect(ids == ["a"])
        #expect(await gate.names == ["first"])
        await peer.stop()
        await server.stop()
    }

    /// A raw peer, initialized at 2025-11-25, of `server` started on an
    /// in-memory pair.
    private func connect(_ server: Server) async throws -> RawPeer {
        let (clientEnd, serverEnd) = await InMemoryTransport.createConnectedPair()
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.withMethodHandler(CallTool.self) { params in
            await gate.ran(params.name)
            _ = await eventually { await gate.isOpen }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "first", stateless: stateless))
        #expect(await eventually { await gate.names == ["first"] })
        try await peer.send(call("x", "second", stateless: stateless))
        // The refusal is sent before the receive loop reads the ping.
        try await peer.sync("after-duplicate")
        let refusals = await peer.received.filter { $0.objectValue?["id"] == "x" }
        #expect(refusals.count == 1)
        let error = refusals.first?.objectValue?["error"]?.objectValue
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.withMethodHandler(CallTool.self) { params in
            await gate.ran(params.name)
            _ = await eventually { await gate.isOpen }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
        }
        let transport = ControlledSendTransport(failing: { $0.contains("already in progress") })
        try await server.start(transport: transport)
        var events = transport.events.makeAsyncIterator()

        await transport.deliver(call("x", "first"))
        #expect(await eventually { await gate.names == ["first"] })
        await transport.deliver(call("x", "second"))
        await transport.deliver(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#)

        // The receive loop sends the refusal before it reads the ping.
        var seen: [String] = []
        while let event = await events.next() {
            seen.append(event)
            if event.hasPrefix("sent "), event.contains(#""id":"after""#) { break }
        }
        #expect(seen.contains { $0.hasPrefix("failed ") && $0.contains("already in progress") })
        #expect(seen.contains("log Failed to send error response"))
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
        let server = Server(name: "TestServer", version: "1.0")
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let started = BatchGate()
        let cancelled = BatchGate()
        await server.withMethodHandler(CallTool.self) { params in
            await started.ran(params.name)
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.ran(params.name)
                throw error
            }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send(call("x", "first"))
        #expect(await eventually { await started.names == ["first"] })
        try await peer.send(call("x", "second"))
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.withMethodHandler(CallTool.self) { params in
            await gate.ran(params.name)
            if params.name == "first" {
                _ = await eventually { await gate.isOpen }
            }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let started = Flag()
        let swallowed = Flag()
        await server.withMethodHandler(CallTool.self) { params in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                // Returns a result although it was cancelled.
                await swallowed.set()
            }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let gate = BatchGate()
        await server.withMethodHandler(CallTool.self) { params in
            await gate.ran(params.name)
            if params.name == "swallow" {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    // Returns a result although it was cancelled.
                }
            }
            return CallTool.Result(content: [.text(text: params.name, annotations: nil, _meta: nil)])
        }
        let peer = try await connect(server)

        try await peer.send("[\(call("a", "swallow")),\(call("b", "other"))]")
        #expect(await eventually { await gate.names == ["swallow"] })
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
        let server = Server(name: "TestServer", version: "1.0", capabilities: .init(tools: .init()))
        let gate = BatchGate()
        let cancelled = BatchGate()
        let firstReturned = Flag()
        await server.withMethodHandler(CallTool.self) { params in
            await gate.ran(params.name)
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await cancelled.ran(params.name)
                if params.name == "first" {
                    // Keeps running after its cancellation until the gate opens.
                    _ = await eventually { await gate.isOpen }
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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CancelledNotification.name)
        defer { Task { await gated.release() } }

        let server = Server(name: "s", version: "1", capabilities: .init(tools: .init()))
        let elicitationStarted = Flag()
        let handlerResumed = Flag()
        let heldTask = TaskHolder<CreateElicitation.Result>()
        await server.withMethodHandler(CallTool.self) { [weak server] _ in
            guard let server else { throw MCPError.internalError("The server is gone") }
            let elicitation = Task {
                try await server.requestElicitation(message: "Confirm?", requestedSchema: .init())
            }
            await heldTask.hold(elicitation)
            _ = try? await elicitation.value
            await handlerResumed.set()
            return CallTool.Result(content: [])
        }

        let client = Client(
            name: "c", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        await client.withElicitationHandler { _ in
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
        let callID = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(callContext.requestID))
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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        await client.withElicitationHandler { _ in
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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let recorder = RecordingTransport(serverTransport)
        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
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
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let recorder = RecordingTransport(serverTransport)
        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let expected = CreateElicitation.Result(action: .accept, content: ["ok": .bool(true)])
        await client.withElicitationHandler { _ in expected }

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
        let handshakeClient = Client(name: "c", version: "1", configuration: .handshake)
        await #expect(throws: MCPError.self) {
            try await connectAnsweringInitialize(handshakeClient, over: failingTransport)
        }
        #expect(await failingTransport.disconnectCount == 1)

        // 2. When the responder fails first (invalid first sent message fails decoding),
        //    the underlying DecodingError is surfaced instead of MCPError.connectionClosed.
        let badTransport = MockTransport()
        try await badTransport.send(Data("not-json".utf8), options: .init())
        let badClient = Client(name: "c", version: "1", configuration: .handshake)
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
        let cancelClient = Client(name: "c", version: "1", configuration: .handshake)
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
        "Deprecated Server.cancelRequest withdraws a pending server request and sends notifications/cancelled",
        .timeLimit(.minutes(1)))
    @available(*, deprecated, message: "Tests the deprecated Server.cancelRequest shim")
    func testDeprecatedServerCancelRequest() async throws {
        let server = Server(name: "s", version: "1")
        // Before start, cancelRequest throws internalError as in 0.12.1.
        await #expect(throws: MCPError.internalError("Server connection not initialized")) {
            try await server.cancelRequest("not-connected", reason: "no connection")
        }

        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let recorder = RecordingTransport(serverTransport)
        let client = Client(
            name: "c", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let started = Flag()
        let clientHandlerCancelled = Flag()
        await client.withElicitationHandler { _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                if error is CancellationError { await clientHandlerCancelled.set() }
                throw error
            }
            return CreateElicitation.Result(action: .decline)
        }

        try await server.start(transport: recorder)
        try await client.connect(transport: clientTransport)

        // 1. Tracked pending server-to-client request: wait for initial send to complete so
        //    cancelRequest deterministically exercises the post-send withdrawal branch.
        let request = CreateElicitation.request(.form(.init(message: "Confirm?", requestedSchema: .init())))
        let pendingTask = try await server.send(request)
        try #require(await eventually { await started.isSet })
        try #require(await eventually { await server.inFlightSendCount == 0 })

        try await server.cancelRequest(request.id, reason: "No longer needed")
        let pendingResult = await outcome(within: .seconds(10)) { try await pendingTask.value }
        #expect(pendingResult.error is CancellationError, "got \(pendingResult)")
        #expect(await eventually { await clientHandlerCancelled.isSet })

        let sent = await recorder.sent
        let matched = sent.first {
            $0.objectValue?["method"] == .string(CancelledNotification.name)
                && $0.objectValue?["params"]?.objectValue?["requestId"]
                    == (try? JSONDecoder().decode(Value.self, from: JSONEncoder().encode(request.id)))
        }
        #expect(matched?.objectValue?["params"]?.objectValue?["reason"] == .string("No longer needed"))

        // 2. Arbitrary untracked ID: sends notifications/cancelled on the connection as in 0.12.1.
        try await server.cancelRequest("legacy-id", reason: "Legacy call")
        let legacySent = await recorder.sent.first {
            $0.objectValue?["method"] == .string(CancelledNotification.name)
                && $0.objectValue?["params"]?.objectValue?["requestId"] == .string("legacy-id")
        }
        #expect(legacySent?.objectValue?["params"]?.objectValue?["reason"] == .string("Legacy call"))

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "Deprecated Server.cancelRequest handles unsent, sending, and already-withdrawn-while-sending phases",
        .timeLimit(.minutes(1)))
    @available(*, deprecated, message: "Tests the deprecated Server.cancelRequest shim")
    func testDeprecatedServerCancelRequestInFlightPhases() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let gated = GatedSendTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await gated.release() } }

        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        await client.withElicitationHandler { _ in
            try await Task.sleep(for: .seconds(60))
            return CreateElicitation.Result(action: .decline)
        }

        try await server.start(transport: gated)
        try await client.connect(transport: clientTransport)

        // 1. .unsent phase: cancelRequest removes the unsent entry; neither request nor cancellation is sent.
        let registrationGate = AsyncGate()
        defer { Task { await registrationGate.release() } }
        await server.setBeforeRegisteringOutgoingRequest {
            await registrationGate.wait()
        }
        let unsentRequest = CreateElicitation.request(.form(.init(message: "Unsent?", requestedSchema: .init())))
        let unsentTask = try await server.send(unsentRequest)
        try #require(await eventually { await registrationGate.isWaiting })
        #expect(await server.unsentRequestCount == 1)

        try await server.cancelRequest(unsentRequest.id, reason: "before-registration")
        #expect(await server.unsentRequestCount == 0)
        await registrationGate.release()
        let unsentResult = await outcome(within: .seconds(10)) { try await unsentTask.value }
        #expect(unsentResult.error is CancellationError, "got \(unsentResult)")
        try #require(await eventually { await server.inFlightSendCount == 0 })
        #expect(await !gated.forwardedMethods.contains(CreateElicitation.name))
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        // 2. .sending -> .withdrawnWhileSending: cancelRequest defers cancellation until send finishes.
        await server.setBeforeRegisteringOutgoingRequest(nil)
        let inFlightRequest = CreateElicitation.request(.form(.init(message: "In flight?", requestedSchema: .init())))
        let inFlightTask = try await server.send(inFlightRequest)
        try #require(await eventually { await gated.isHeld })

        try await server.cancelRequest(inFlightRequest.id, reason: "first-cancel")
        #expect(await server.pendingWithdrawalCount == 1)
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        // 3. .withdrawnWhileSending: a second cancelRequest must not send a premature or duplicate cancellation.
        try await server.cancelRequest(inFlightRequest.id, reason: "duplicate-cancel")
        #expect(await server.pendingWithdrawalCount == 1)
        #expect(await !gated.forwardedMethods.contains(CancelledNotification.name))

        await gated.release()
        let inFlightResult = await outcome(within: .seconds(10)) { try await inFlightTask.value }
        #expect(inFlightResult.error is CancellationError, "got \(inFlightResult)")
        try #require(await eventually { await server.inFlightSendCount == 0 })

        let requestIndex = try #require(await gated.firstIndex(method: CreateElicitation.name))
        let cancelIndex = try #require(await gated.firstIndex(method: CancelledNotification.name))
        #expect(requestIndex < cancelIndex)

        let cancellations = await gated.forwarded.filter {
            $0.objectValue?["method"] == .string(CancelledNotification.name)
        }
        #expect(cancellations.count == 1)
        let expectedID = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(inFlightRequest.id))
        #expect(cancellations.first?.objectValue?["params"]?.objectValue?["requestId"] == expectedID)
        #expect(cancellations.first?.objectValue?["params"]?.objectValue?["reason"] == .string("first-cancel"))

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "A stale failed send from a stopped run does not fail a restarted run's request with the same ID",
        .timeLimit(.minutes(1)))
    func testStaleFailedSendAfterRestartDoesNotFailNewRunRequest() async throws {
        let server = Server(name: "s", version: "1")
        let reusedID: ID = .string("reused-id")

        // Run 1: pause the send on gated1, then stop() the server.
        let (clientTransport1, serverTransport1) = await InMemoryTransport.createConnectedPair()
        let gated1 = GatedSendTransport(serverTransport1, gatingMethod: CreateElicitation.name)
        defer { Task { await gated1.release() } }
        let client1 = Client(
            name: "c1", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        try await server.start(transport: gated1)
        try await client1.connect(transport: clientTransport1)

        let request1 = CreateElicitation.request(
            id: reusedID, .form(.init(message: "Run 1", requestedSchema: .init())))
        let task1 = try await server.send(request1)
        try #require(await eventually { await gated1.isHeld })

        await server.stop()
        let result1 = await outcome(within: .seconds(10)) { try await task1.value }
        #expect(result1.mcpError == .internalError("Server disconnected"))
        await client1.disconnect()

        // Run 2: restart the same server and send a new request reusing the same ID.
        let (clientTransport2, serverTransport2) = await InMemoryTransport.createConnectedPair()
        let client2 = Client(
            name: "c2", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let run2Started = Flag()
        let answerGate = AsyncGate()
        defer { Task { await answerGate.release() } }
        let expected = CreateElicitation.Result(action: .accept, content: ["run": .int(2)])
        await client2.withElicitationHandler { _ in
            await run2Started.set()
            await answerGate.wait()
            return expected
        }
        try await server.start(transport: serverTransport2)
        try await client2.connect(transport: clientTransport2)

        let request2 = CreateElicitation.request(
            id: reusedID, .form(.init(message: "Run 2", requestedSchema: .init())))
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

    @Test(
        "Deprecated Server.cancelRequest sends no cancellation if the request was answered while still sending",
        .timeLimit(.minutes(1)))
    @available(*, deprecated, message: "Tests the deprecated Server.cancelRequest shim")
    func testDeprecatedServerCancelRequestAnsweredWhileSending() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let postGate = PostSendGateTransport(serverTransport, gatingMethod: CreateElicitation.name)
        defer { Task { await postGate.release() } }

        let server = Server(name: "s", version: "1")
        let client = Client(
            name: "c", version: "1",
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let expected = CreateElicitation.Result(action: .accept, content: ["ok": .bool(true)])
        await client.withElicitationHandler { _ in expected }

        try await server.start(transport: postGate)
        try await client.connect(transport: clientTransport)

        // PostSendGateTransport forwards CreateElicitation to the client and then suspends
        // before returning from send(), so the client answers while outgoingRequestPhases[id]
        // is still .sending.
        let request = CreateElicitation.request(.form(.init(message: "Confirm?", requestedSchema: .init())))
        let pendingTask = try await server.send(request)
        try #require(await eventually { await postGate.isHeld })
        let answer = try await pendingTask.value
        #expect(answer == expected)
        #expect(await server.inFlightSendCount == 1)

        // The request is already answered while its initial send is unwinding: cancelRequest
        // must be a no-op and must not fall through to notify(_:).
        try await server.cancelRequest(request.id, reason: "answered-while-sending")

        await postGate.release()
        try #require(await eventually { await server.inFlightSendCount == 0 })
        #expect(await !postGate.forwardedMethods.contains(CancelledNotification.name))

        await client.disconnect()
        await server.stop()
    }
}

/// Forwards the first outgoing send matching `gatingMethod` to `wrapped`, then
/// pauses before returning from `send(_:options:)` until `release()` is called.
private actor PostSendGateTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private var gatingMethod: String?
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var forwarded: [Value] = []

    init(_ wrapped: any Transport, gatingMethod: String) {
        self.wrapped = wrapped
        self.gatingMethod = gatingMethod
    }

    var isHeld: Bool { continuation != nil }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let value = try? JSONDecoder().decode(Value.self, from: data)
        if let value { forwarded.append(value) }
        try await wrapped.send(data, options: options)
        let method = value?.objectValue?["method"]?.stringValue
        if let target = gatingMethod, method == target {
            gatingMethod = nil
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }

    var forwardedMethods: [String] {
        forwarded.map { $0.objectValue?["method"]?.stringValue ?? ($0.objectValue?["result"] != nil ? "result" : "?") }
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
    func open() { isOpen = true }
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
