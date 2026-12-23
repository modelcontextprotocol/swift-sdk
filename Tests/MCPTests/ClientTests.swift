import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@Suite("Client Tests", .timeLimit(.minutes(2)))
struct ClientTests {
    @Test("Client connect and disconnect")
    func testClientConnectAndDisconnect() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        #expect(await transport.isConnected == false)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        let result = try await client.connect(transport: transport)
        #expect(await transport.isConnected == true)
        #expect(result.protocolVersion == Version.latestHandshake)
        await client.disconnect()
        #expect(await transport.isConnected == false)
        initTask.cancel()
    }

    @Test(
        "Ping request",
        .timeLimit(.minutes(2))
    )
    func testClientPing() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Answer the initialize request once it is sent
        let initTask = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentData.first)
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            let response = Initialize.response(
                id: request.id,
                result: .init(
                    protocolVersion: Version.latestHandshake,
                    capabilities: .init(),
                    serverInfo: .init(name: "TestServer", version: "1.0"),
                    instructions: nil
                )
            )
            try await transport.queue(response: response)
        }

        let result = try await client.connect(transport: transport)
        try await initTask.value
        #expect(result.protocolVersion == Version.latestHandshake)
        #expect(result.serverInfo?.name == "TestServer")
        #expect(result.serverInfo?.version == "1.0")

        let pingTask = Task {
            try await client.ping()
        }

        // Initialize + Initialized notification + Ping
        try await transport.waitForSentMessages(count: 3)
        #expect(await transport.sentMessages.count == 3)
        let pingData = try #require(await transport.sentData.last)
        let ping = try JSONDecoder().decode(Request<Ping>.self, from: pingData)
        #expect(ping.method == Ping.name)

        try await transport.queue(response: Response<Ping>(id: ping.id, result: .init()))
        try await pingTask.value

        await client.disconnect()
    }

    @Test("Connection failure handling")
    func testClientConnectionFailure() async {
        let transport = MockTransport()
        await transport.setFailConnect(true)
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        do {
            try await client.connect(transport: transport)
            #expect(Bool(false), "Expected connection to fail")
        } catch let error as MCPError {
            if case MCPError.transportError = error {
                #expect(Bool(true))
            } else {
                #expect(Bool(false), "Expected transport error")
            }
        } catch {
            #expect(Bool(false), "Expected MCP.Error")
        }
    }

    @Test("Send failure handling")
    func testClientSendFailure() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        // Connect first without failure
        try await client.connect(transport: transport)
        initTask.cancel()

        // Now set the transport to fail sends
        await transport.setFailSend(true)

        do {
            try await client.ping()
            #expect(Bool(false), "Expected ping to fail")
        } catch let error as MCPError {
            if case MCPError.transportError = error {
                #expect(Bool(true))
            } else {
                #expect(Bool(false), "Expected transport error, got \(error)")
            }
        } catch {
            #expect(Bool(false), "Expected MCP.Error")
        }

        await client.disconnect()
    }

    @Test("Strict configuration - capabilities check")
    func testStrictConfiguration() async throws {
        let transport = MockTransport()
        let config = Client.Configuration.strictHandshake
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: config)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        do {
            _ = try await client.listPrompts()
            #expect(Bool(false), "Expected listPrompts to fail in strict mode")
        } catch let error as MCPError {
            if case MCPError.methodNotFound = error {
                #expect(Bool(true))
            } else {
                #expect(Bool(false), "Expected methodNotFound error, got \(error)")
            }
        } catch {
            #expect(Bool(false), "Expected MCP.Error")
        }

        // Initialize request + Initialized notification; no prompts/list
        #expect(await transport.sentMessages.count == 2)

        await client.disconnect()
    }

    @Test("Non-strict configuration - capabilities check")
    func testNonStrictConfiguration() async throws {
        let transport = MockTransport()
        let config = Client.Configuration.handshake
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: config)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        // A non-strict client sends prompts/list although the server has no prompts capability
        let promptsTask = Task {
            try await client.listPrompts()
        }

        // Initialize request + Initialized notification + prompts/list
        try await transport.waitForSentMessages(count: 3)
        let data = try #require(await transport.sentData.last)
        let decodedRequest = try JSONDecoder().decode(Request<ListPrompts>.self, from: data)
        #expect(decodedRequest.method == ListPrompts.name)

        let errorResponse = Response<ListPrompts>(
            id: decodedRequest.id,
            error: MCPError.methodNotFound("Test: Prompts capability not available")
        )
        try await transport.queue(response: errorResponse)

        do {
            _ = try await promptsTask.value
            #expect(Bool(false), "Expected listPrompts to fail in non-strict mode")
        } catch let error as MCPError {
            if case MCPError.methodNotFound = error {
                #expect(Bool(true))
            } else {
                #expect(Bool(false), "Expected methodNotFound error, got \(error)")
            }
        } catch {
            #expect(Bool(false), "Expected MCP.Error")
        }

        await client.disconnect()
    }

    @Test("Batch request - success")
    func testBatchRequestSuccess() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        let request1 = Ping.request()
        let request2 = Ping.request()
        var resultTask1: RequestHandle<Ping.Result>?
        var resultTask2: RequestHandle<Ping.Result>?

        try await client.withBatch { batch in
            resultTask1 = try await batch.add(request1)
            resultTask2 = try await batch.add(request2)
        }

        // Check if batch message was sent (after initialize and initialized notification)
        let sentMessages = await transport.sentMessages
        #expect(sentMessages.count == 3)  // Initialize request + Initialized notification + Batch

        guard let batchData = sentMessages.last?.data(using: .utf8) else {
            #expect(Bool(false), "Failed to get batch data")
            return
        }

        // Verify the sent batch contains the two requests
        let decoder = JSONDecoder()
        let sentRequests = try decoder.decode([AnyRequest].self, from: batchData)
        #expect(sentRequests.count == 2)
        #expect(sentRequests.first?.id == request1.id)
        #expect(sentRequests.first?.method == Ping.name)
        #expect(sentRequests.last?.id == request2.id)
        #expect(sentRequests.last?.method == Ping.name)

        // Prepare batch response
        let response1 = Response<Ping>(id: request1.id, result: .init())
        let response2 = Response<Ping>(id: request2.id, result: .init())
        let anyResponse1 = try AnyResponse(response1)
        let anyResponse2 = try AnyResponse(response2)

        // Queue the batch response
        try await transport.queue(batch: [anyResponse1, anyResponse2])

        // Wait for results and verify
        guard let task1 = resultTask1, let task2 = resultTask2 else {
            #expect(Bool(false), "Result tasks not created")
            return
        }

        _ = try await task1.value  // Should succeed
        _ = try await task2.value  // Should succeed

        #expect(Bool(true))  // Reaching here means success

        await client.disconnect()
    }

    @Test("Batch request - mixed success/error")
    func testBatchRequestMixed() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        let request1 = Ping.request()  // Success
        let request2 = Ping.request()  // Error

        var resultTasks: [RequestHandle<Ping.Result>] = []

        try await client.withBatch { batch in
            resultTasks.append(try await batch.add(request1))
            resultTasks.append(try await batch.add(request2))
        }

        // Check if batch message was sent (after initialize and initialized notification)
        #expect(await transport.sentMessages.count == 3)  // Initialize request + Initialized notification + Batch

        // Prepare batch response (success for 1, error for 2)
        let response1 = Response<Ping>(id: request1.id, result: .init())
        let error = MCPError.internalError("Simulated batch error")
        let response2 = Response<Ping>(id: request2.id, error: error)
        let anyResponse1 = try AnyResponse(response1)
        let anyResponse2 = try AnyResponse(response2)

        // Queue the batch response
        try await transport.queue(batch: [anyResponse1, anyResponse2])

        // Wait for results and verify
        #expect(resultTasks.count == 2)
        guard resultTasks.count == 2 else {
            #expect(Bool(false), "Expected 2 result tasks")
            return
        }

        let task1 = resultTasks[0]
        let task2 = resultTasks[1]

        _ = try await task1.value  // Task 1 should succeed

        do {
            _ = try await task2.value  // Task 2 should fail
            #expect(Bool(false), "Task 2 should have thrown an error")
        } catch let mcpError as MCPError {
            if case .internalError(let message) = mcpError {
                #expect(message == "Simulated batch error")
            } else {
                #expect(Bool(false), "Expected internalError, got \(mcpError)")
            }
        } catch {
            #expect(Bool(false), "Expected MCPError, got \(error)")
        }

        await client.disconnect()
    }

    @Test("Batch request - empty")
    func testBatchRequestEmpty() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        // Call withBatch but don't add any requests
        try await client.withBatch { _ in
            // No requests added
        }

        // Check that only initialize message and initialized notification were sent
        #expect(await transport.sentMessages.count == 2)  // Initialize request + Initialized notification

        await client.disconnect()
    }

    @Test("Notify method sends notifications")
    func testClientNotify() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        // Create a test notification
        let notification = InitializedNotification.message()
        try await client.notify(notification)

        // Verify notification was sent (in addition to initialize and initialized notification)
        #expect(await transport.sentMessages.count == 3)  // Initialize request + Initialized notification + Custom notification

        if let sentMessage = await transport.sentMessages.last,
            let data = sentMessage.data(using: .utf8)
        {

            // Decode as Message<InitializedNotification>
            let decoder = JSONDecoder()
            do {
                let decodedNotification = try decoder.decode(
                    Message<InitializedNotification>.self, from: data)
                #expect(decodedNotification.method == InitializedNotification.name)
            } catch {
                #expect(Bool(false), "Failed to decode notification: \(error)")
            }
        } else {
            #expect(Bool(false), "No message was sent")
        }

        await client.disconnect()
    }

    @Test("Initialize sends initialized notification")
    func testClientInitializeNotification() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Answer the initialize request once it is sent
        let initTask = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentData.first)
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            let response = Initialize.response(
                id: request.id,
                result: .init(
                    protocolVersion: Version.latestHandshake,
                    capabilities: .init(),
                    serverInfo: .init(name: "TestServer", version: "1.0"),
                    instructions: nil
                )
            )
            try await transport.queue(response: response)
        }

        try await client.connect(transport: transport)
        try await initTask.value

        // Verify that two messages were sent: initialize request and initialized notification
        let sentData = await transport.sentData
        #expect(sentData.count == 2)
        try #require(sentData.count >= 2)

        let decoder = JSONDecoder()
        let request = try decoder.decode(Request<Initialize>.self, from: sentData[0])
        #expect(request.method == Initialize.name)
        let decodedNotification = try decoder.decode(
            Message<InitializedNotification>.self, from: sentData[1])
        #expect(decodedNotification.method == InitializedNotification.name)

        await client.disconnect()
    }

    @Test(
        "Connect fails when the server answers initialize with an unsupported protocol version",
        arguments: ["1999-01-01", Version.v2026_07_28])
    func testConnectRejectsUnsupportedProtocolVersion(version: String) async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        let responder = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentData.first)
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: version,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0")
                    )
                ))
        }

        await #expect(
            throws: MCPError.internalError("Server's protocol version is not supported: \(version)")
        ) {
            try await client.connect(transport: transport)
        }
        try await responder.value

        // Only the initialize request went out: no notifications/initialized.
        #expect(await transport.sentData.count == 1)
        #expect(await transport.isConnected == false)
        #expect(await client.connectionInfo == nil)
        #expect(await !client.isConnected)
    }

    @Test("Race condition between send error and response")
    func testSendErrorResponseRace() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        // Set up the transport to fail sends from the start
        await transport.setFailSend(true)

        // Create a ping request to get the ID
        let request = Ping.request()

        // Create a response for the request and queue it immediately
        let response = Response<Ping>(id: request.id, result: .init())
        let anyResponse = try AnyResponse(response)
        try await transport.queue(response: anyResponse)

        // Now attempt to send the request - this should fail due to send error
        // but the response handler might also try to process the queued response
        do {
            _ = try await client.ping()
            #expect(Bool(false), "Expected send to fail")
        } catch let error as MCPError {
            if case .transportError = error {
                #expect(Bool(true))
            } else {
                #expect(Bool(false), "Expected transport error, got \(error)")
            }
        } catch {
            #expect(Bool(false), "Expected MCPError, got \(error)")
        }

        // Verify no continuation misuse occurred
        // (If it did, the test would have crashed)

        await client.disconnect()
    }

    @Test("Race condition between response and send error")
    func testResponseSendErrorRace() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Set up a task to handle the initialize response
        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "TestServer", version: "1.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }

        try await client.connect(transport: transport)
        initTask.cancel()

        // Create a ping request to get the ID
        let request = Ping.request()

        // Create a response for the request and queue it immediately
        let response = Response<Ping>(id: request.id, result: .init())
        let anyResponse = try AnyResponse(response)
        try await transport.queue(response: anyResponse)

        // Set up the transport to fail sends
        await transport.setFailSend(true)

        // Now attempt to send the request
        // The response might be processed before the send error occurs
        do {
            _ = try await client.ping()
            // In this case, the response handler won the race and the request succeeded
            #expect(Bool(true), "Response handler won the race - request succeeded")
        } catch let error as MCPError {
            if case .transportError = error {
                // In this case, the send error handler won the race
                #expect(Bool(true), "Send error handler won the race - request failed")
            } else {
                #expect(Bool(false), "Expected transport error, got \(error)")
            }
        } catch {
            #expect(Bool(false), "Expected MCPError, got \(error)")
        }

        // Verify no continuation misuse occurred
        // (If it did, the test would have crashed)

        await client.disconnect()
    }

    /// A strict handshake client connected to `transport`, which answers
    /// initialize with `capabilities`.
    private func connectStrictClient(
        _ transport: MockTransport, serverCapabilities capabilities: Server.Capabilities
    ) async throws -> Client {
        let client = Client(info: .init(name: "c", version: "1"), configuration: .strictHandshake)
        try await connectAnsweringInitialize(client, over: transport, serverCapabilities: capabilities)
        return client
    }

    @Test(
        "Strict client refuses a resource subscription unless the server declares subscribe: true",
        arguments: [
            Server.Capabilities(resources: .init()),
            Server.Capabilities(resources: .init(subscribe: false)),
            Server.Capabilities(resources: .init(listChanged: true)),
            Server.Capabilities(),
        ])
    func strictSubscriptionRefused(capabilities: Server.Capabilities) async throws {
        let transport = MockTransport()
        let client = try await connectStrictClient(transport, serverCapabilities: capabilities)
        let refusal = MCPError.methodNotFound("Resource subscription is not supported by the server")

        await #expect(throws: refusal) { try await client.subscribeToResource(uri: "test://a") }
        await #expect(throws: refusal) { try await client.unsubscribeFromResource(uri: "test://a") }
        // initialize and notifications/initialized only
        #expect(await transport.sentData.count == 2)
        await client.disconnect()
    }

    @Test("Strict client sends a resource subscription when the server declares subscribe: true")
    func strictSubscriptionSent() async throws {
        let transport = MockTransport()
        let client = try await connectStrictClient(
            transport, serverCapabilities: .init(resources: .init(subscribe: true)))

        /// Answers message `count`, which must be a `method` request for test://a.
        @Sendable func answer(_ method: String, at count: Int) async throws {
            try await transport.waitForSentMessages(count: count)
            let data = try #require(await transport.sentData.last)
            let message = try #require(try JSONDecoder().decode(Value.self, from: data).objectValue)
            #expect(message["method"]?.stringValue == method)
            #expect(message["params"] == .object(["uri": "test://a"]))
            let reply: Value = .object(["jsonrpc": "2.0", "id": try #require(message["id"]), "result": .object([:])])
            await transport.queue(data: try JSONEncoder().encode(reply))
        }

        let subscribed = Task { try await answer(SubscribeToResource.name, at: 3) }
        try await client.subscribeToResource(uri: "test://a")
        try await subscribed.value
        #expect(await client.subscribedResourceURIs == ["test://a"])

        let unsubscribed = Task { try await answer(UnsubscribeFromResource.name, at: 4) }
        try await client.unsubscribeFromResource(uri: "test://a")
        try await unsubscribed.value
        #expect(await client.subscribedResourceURIs.isEmpty)
        await client.disconnect()
    }

    @Test("At 2026-07-28 a strict client refuses subscribe: false and opens no listen stream")
    func strictStatelessSubscriptionRefused() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init(subscribe: false)))
        await server.setHandler(for: ListResources.self) { _, _ in .init(resources: []) }
        try await server.start(transport: serverTransport)
        let recording = RecordingTransport(clientTransport)
        let client = Client(info: .init(name: "c", version: "1"), configuration: Client.Configuration(isStrict: true))
        try await client.connect(transport: recording)
        #expect(await client.connectionInfo?.isStateless == true)

        await #expect(throws: MCPError.methodNotFound("Resource subscription is not supported by the server")) {
            try await client.subscribeToResource(uri: "test://a")
        }
        #expect(await client.subscribedResources.isEmpty)
        #expect(await client.notificationStream == nil)
        // Not subscribed, so there is nothing to unsubscribe from.
        try await client.unsubscribeFromResource(uri: "test://a")

        // A request after both calls: a listen stream opened by either would be sent before it.
        _ = try await client.listResources()
        let methods = await recording.methods
        #expect(methods.contains(ListResources.name))
        #expect(!methods.contains(OpenSubscriptionStream.name))

        await client.disconnect()
        await server.stop()
    }

    @Test("Client.Configuration(isStrict: true) encodes strict: true")
    func testStrictConfigurationWireKey() throws {
        let configuration = Client.Configuration(isStrict: true)
        let wire = try wireString(configuration)
        #expect(wire.contains(#""strict":true"#))
        let decoded = try JSONDecoder().decode(Client.Configuration.self, from: Data(wire.utf8))
        #expect(decoded == configuration)
        #expect(decoded.isStrict)
    }

    @Test("ProtocolMode.stateless(version:) preserves its saved wire form")
    func testProtocolModeStatelessWireForm() throws {
        let mode = Client.ProtocolMode.stateless(version: "2026-07-28")
        let wire = try wireString(mode)
        #expect(wire == #"{"stateless":{"_0":"2026-07-28"}}"#)
        let decoded = try JSONDecoder().decode(Client.ProtocolMode.self, from: Data(wire.utf8))
        #expect(decoded == mode)
    }

    @Test("Client.Capabilities.Elicitation(form: nil, url: .init()) encodes as {\"url\":{}}")
    func testElicitationURLModeCapabilityWireForm() throws {
        let capability = Client.Capabilities.Elicitation(form: nil, url: Client.Capabilities.Elicitation.URLMode())
        let wire = try wireString(capability)
        #expect(wire == #"{"url":{}}"#)
        let decoded = try JSONDecoder().decode(Client.Capabilities.Elicitation.self, from: Data(wire.utf8))
        #expect(decoded == capability)
    }

    @Test("Client.Capabilities.Roots listChanged defaults to false, omits false on the wire, and rejects non-booleans")
    func testClientCapabilitiesRootsFlagCodec() throws {
        let decoder = JSONDecoder()

        let empty = try decoder.decode(Client.Capabilities.Roots.self, from: Data("{}".utf8))
        #expect(empty.listChanged == false)

        let enabled = try decoder.decode(
            Client.Capabilities.Roots.self, from: Data(#"{"listChanged":true}"#.utf8))
        #expect(enabled.listChanged == true)

        for json in [#"{"listChanged":false}"#, #"{"listChanged":null}"#] {
            let decoded = try decoder.decode(Client.Capabilities.Roots.self, from: Data(json.utf8))
            #expect(decoded.listChanged == false)
        }

        for bad in [#"{"listChanged":"yes"}"#, #"{"listChanged":1}"#] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(Client.Capabilities.Roots.self, from: Data(bad.utf8))
            }
        }

        #expect(try wireString(Client.Capabilities.Roots()) == "{}")
        #expect(try wireString(Client.Capabilities.Roots(listChanged: false)) == "{}")
        #expect(try wireString(Client.Capabilities.Roots(listChanged: true)) == #"{"listChanged":true}"#)
    }

    @Test("Calling notify, send, withBatch, or subscribeToResource before connect throws notConnected")
    func testOperationsBeforeConnectThrowNotConnected() async throws {
        let client = Client(info: .init(name: "TestClient", version: "1.0"))

        await #expect(throws: MCPError.notConnected) {
            try await client.notify(InitializedNotification.message())
        }
        await #expect(throws: MCPError.notConnected) {
            _ = try await client.send(Ping.request())
        }
        await #expect(throws: MCPError.notConnected) {
            try await client.withBatch { _ in }
        }
        await #expect(throws: MCPError.notConnected) {
            try await client.subscribeToResource(uri: "file:///example.txt")
        }
    }

    @Test("Batch.add after withBatch returns throws requestFinished")
    func testLateBatchAddThrowsRequestFinished() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "TestServer", version: "1.0"))
        try await server.start(transport: serverTransport)

        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)
        _ = try await client.connect(transport: clientTransport)

        let escaped = try await client.withBatch { $0 }
        await #expect(throws: MCPError.requestFinished) {
            _ = try await escaped.add(Ping.request())
        }

        await client.disconnect()
        await server.stop()
    }
}

@Suite("Client undecodable responses", .timeLimit(.minutes(2)))
struct ClientUndecodableResponseTests {
    private struct ServerResult: MCP.Method {
        static let name = "test/malformed-result"
        typealias Result = Value
    }

    private struct ExpectedResult: MCP.Method {
        static let name = ServerResult.name

        struct Result: Codable, Hashable, Sendable {
            let count: Int
        }
    }

    @Test("A malformed result keeps its raw value and decoding error")
    func malformedResult() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init())
        await server.setHandler(for: ServerResult.self) { _, _ in ["count": "not a number"] }
        try await server.start(transport: serverTransport)

        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        let context = try await client.send(ExpectedResult.request())
        do {
            _ = try await context.value
            Issue.record("Expected a response decoding error")
        } catch let error as ResultDecodingError {
            #expect(error.expectedTypeName == String(reflecting: ExpectedResult.Result.self))
            #expect(error.rawResult.objectValue?["count"] == "not a number")
            #expect(error.rawResult.objectValue?["_meta"] != nil)
            #expect(error.description.contains(error.expectedTypeName))
            #expect(error.localizedDescription.contains(error.expectedTypeName))
            #expect(error.description.contains("count: Expected to decode Int"))
            #expect(error.localizedDescription.contains("count: Expected to decode Int"))
            #expect(!error.description.contains("DecodingError.Context"))
            #expect(!error.description.contains("not a number"))
            #expect(!String(describing: error).contains("not a number"))
            #expect(!error.localizedDescription.contains("not a number"))
            guard case .typeMismatch(let type, let context) = error.underlyingError as? DecodingError else {
                Issue.record("Expected an Int decoding error")
                return
            }
            #expect(String(reflecting: type) == String(reflecting: Int.self))
            #expect(context.codingPath.map(\.stringValue) == ["count"])
        }
    }

    @Test("A result decoding error built by a caller keeps its fields")
    func responseDecodingErrorInit() {
        struct Underlying: Swift.Error, CustomStringConvertible {
            var description: String { "bad shape" }
        }
        let error = ResultDecodingError(
            expectedTypeName: "Example.Result", rawResult: ["secret": "value"], underlyingError: Underlying())
        #expect(error.expectedTypeName == "Example.Result")
        #expect(error.rawResult == ["secret": "value"])
        #expect(error.underlyingError is Underlying)
        #expect(error.localizedDescription == "Could not decode the result as Example.Result: bad shape")
        #expect(!String(describing: error).contains("secret"))
    }

    @Test("A result decoding error prints a decoding error as its path and reason")
    func responseDecodingErrorSummary() {
        struct Key: CodingKey {
            let stringValue: String
            let intValue: Int?
            init(stringValue: String) { (self.stringValue, self.intValue) = (stringValue, nil) }
            init(intValue: Int) { (self.stringValue, self.intValue) = ("Index \(intValue)", intValue) }
        }
        func summary(_ underlying: DecodingError) -> String {
            ResultDecodingError(expectedTypeName: "R", rawResult: .null, underlyingError: underlying).description
        }
        let nested = DecodingError.Context(
            codingPath: [Key(stringValue: "content"), Key(intValue: 0), Key(stringValue: "text")],
            debugDescription: "Expected to decode String but found a number instead.")
        #expect(
            summary(.typeMismatch(String.self, nested))
                == "Could not decode the result as R: content[0].text: Expected to decode String but found a number instead.")
        let root = DecodingError.Context(codingPath: [], debugDescription: "The given data was not valid JSON.")
        #expect(summary(.dataCorrupted(root)) == "Could not decode the result as R: The given data was not valid JSON.")
    }

    /// A handshake client connected to `transport`, which answers initialize.
    private func connect(_ transport: MockTransport) async throws -> Client {
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let answer = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentMessages.last?.data(using: .utf8))
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake, capabilities: .init(),
                        serverInfo: .init(name: "s", version: "1"), instructions: nil)))
        }
        _ = try await client.connect(transport: transport)
        try await answer.value
        return client
    }

    @Test(
        "An answer that does not decode fails the request it names",
        arguments: [
            #"{"jsonrpc":"2.0","id":"ID","error":{"code":"bad","message":"x"}}"#,
            #"{"jsonrpc":"2.0","id":"ID","error":{"message":"x"}}"#,
            #"{"id":"ID","result":{}}"#,
            // HTTPClientTransport ends the stream on these too.
            #"{"id":"ID","method":7,"result":{}}"#,
            #"{"id":"ID","method":null,"error":{"code":-32603,"message":"x"}}"#,
        ])
    func undecodableAnswer(_ template: String) async throws {
        let transport = MockTransport()
        let client = try await connect(transport)
        let request = Ping.request()
        let context = try await client.send(request)
        await transport.queue(data: Data(template.replacingOccurrences(of: "ID", with: request.id.description).utf8))

        await #expect(throws: MCPError.internalError("The server sent an invalid response")) {
            try await context.value
        }
        await client.disconnect()
    }

    @Test("An undecodable message for no pending request changes nothing")
    func unknownID() async throws {
        let transport = MockTransport()
        let client = try await connect(transport)
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"other","error":{"code":"bad"}}"#.utf8))
        let request = Ping.request()
        let context = try await client.send(request)
        try await transport.queue(response: Ping.response(id: request.id))
        _ = try await context.value
        await client.disconnect()
    }

    @Test("A malformed message with a method reusing a pending id does not fail the pending request")
    func malformedRequestReusingPendingID() async throws {
        let transport = MockTransport()
        let client = try await connect(transport)
        let request = Ping.request()
        let context = try await client.send(request)
        await transport.queue(
            data: Data(#"{"jsonrpc":"1.0","id":"\#(request.id)","method":"ping"}"#.utf8))
        try await transport.queue(response: Ping.response(id: request.id))
        _ = try await context.value
        await client.disconnect()
    }

    @Test(
        "Null-id responses and results do not match a pending empty-string request",
        arguments: [
            #"{"jsonrpc":"2.0","id":null,"result":{"spoofed":true}}"#,
            #"{"jsonrpc":"2.0","id":null,"method":"test/malformed-result","result":{"spoofed":true}}"#,
            #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"jsonrpc":"2.0","id":null,"method":"test/malformed-result","error":{"code":-32603,"message":"x"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":{"spoofed":true},"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":1e400,"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"jsonrpc":"2.0","id":null,"error":{"code":"bad","message":"x"}}"#,
            #"{"id":null,"error":{"code":-32700,"message":"Parse error"}}"#,
            #"[{"jsonrpc":"2.0","id":null,"result":{"spoofed":true}}]"#,
            #"[{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}]"#,
        ])
    func nullIDDoesNotMatchEmptyStringRequest(_ body: String) async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.null-id") { _ in log })
        let client = try await connect(transport)
        let context = try await client.send(ServerResult.request(id: .string("")))

        await transport.queue(data: Data(body.utf8))
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"","result":{"real":true}}"#.utf8))

        let value = try await context.value
        #expect(value == ["real": true])
        #expect(!log.messages.contains { $0.contains("Attempted to handle response for already removed request") })
        await client.disconnect()
    }

    @Test("A batch with an unattributed null-id error still delivers valid responses without touching empty-string id")
    func batchWithUnattributedErrorDeliversValidResponses() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.null-id") { _ in log })
        let client = try await connect(transport)
        let emptyContext = try await client.send(ServerResult.request(id: .string("")))
        let realContext = try await client.send(ServerResult.request(id: "real"))

        await transport.queue(
            data: Data(
                #"[{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}},{"jsonrpc":"2.0","id":"real","result":{"ok":true}}]"#
                    .utf8))
        #expect(try await realContext.value == ["ok": true])

        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"","result":{"empty":true}}"#.utf8))
        #expect(try await emptyContext.value == ["empty": true])
        #expect(log.messages.contains { $0.contains("Received response with null ID") })
        #expect(!log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        #expect(!log.messages.contains { $0.contains("Unexpected message received by client") })
        await client.disconnect()
    }

    @Test(
        "Invalid null-id messages are logged as unexpected, not handled as responses",
        arguments: [
            #"{"jsonrpc":"2.0","id":null,"result":{}}"#,
            #"{"jsonrpc":"2.0","id":null,"method":"test/malformed-result","error":{"code":-32603,"message":"x"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":1e400,"error":{"code":-32700,"message":"Parse error"}}"#,
        ])
    func invalidNullIDMessageLoggedAsUnexpected(_ body: String) async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.null-id") { _ in log })
        let client = try await connect(transport)

        await transport.queue(data: Data(body.utf8))
        let ping = Ping.request()
        let context = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await context.value

        #expect(log.messages.contains { $0.contains("Unexpected message received by client") })
        #expect(!log.messages.contains { $0.contains("Received response with null ID") })
        #expect(!log.messages.contains { $0.contains("Attempted to handle response for already removed request") })
        await client.disconnect()
    }

    @Test("Real empty-string id errors still fail the pending empty-string request")
    func emptyStringIDErrorFailsPendingRequest() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.empty-id") { _ in log })
        let client = try await connect(transport)

        let validErrorContext = try await client.send(ServerResult.request(id: .string("")))
        await transport.queue(
            data: Data(#"{"jsonrpc":"2.0","id":"","error":{"code":-32602,"message":"bad"}}"#.utf8))
        await #expect(throws: MCPError.invalidParams("bad")) {
            try await validErrorContext.value
        }

        let malformedErrorContext = try await client.send(ServerResult.request(id: .string("")))
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"","error":{"code":"bad"}}"#.utf8))
        await #expect(throws: MCPError.internalError("The server sent an invalid response")) {
            try await malformedErrorContext.value
        }
        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value
        await client.disconnect()
        #expect(log.messages.contains { $0.contains("Unexpected message received by client") })
        #expect(!log.messages.contains { $0.contains("Received response with null ID") })
    }

    @Test("A batch with an invalid null-id result still delivers valid sibling responses")
    func batchWithNullIDResultDeliversValidSiblings() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-null-result") { _ in log })
        let client = try await connect(transport)
        let emptyContext = try await client.send(ServerResult.request(id: .string("")))
        let realContext = try await client.send(ServerResult.request(id: "real"))

        await transport.queue(
            data: Data(
                #"[{"jsonrpc":"2.0","id":null,"result":{"spoofed":true}},{"jsonrpc":"2.0","id":"real","result":{"ok":true}}]"#
                    .utf8))
        #expect(try await realContext.value == ["ok": true])

        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"","result":{"empty":true}}"#.utf8))
        #expect(try await emptyContext.value == ["empty": true])
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        await client.disconnect()
    }

    @Test("A batch with an undecodable answer fails that request and delivers valid siblings")
    func batchWithUndecodableAnswerFailsNamedRequest() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-undecodable") { _ in log })
        let client = try await connect(transport)
        let badContext = try await client.send(ServerResult.request(id: "bad"))
        let realContext = try await client.send(ServerResult.request(id: "real"))

        await transport.queue(
            data: Data(
                #"[{"jsonrpc":"2.0","id":"bad","error":{"message":"missing code"}},{"jsonrpc":"2.0","id":"real","result":{"ok":true}}]"#
                    .utf8))
        #expect(try await realContext.value == ["ok": true])
        await #expect(throws: MCPError.internalError("The server sent an invalid response")) {
            try await badContext.value
        }
        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        await client.disconnect()
    }

    @Test(
        "Empty and malformed response batches are logged as unexpected",
        arguments: ["[]", " [] ", "\u{FEFF}[]", "[1,"])
    func emptyBatchLoggedAsUnexpected(_ body: String) async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.empty-batch") { _ in log })
        let client = try await connect(transport)

        await transport.queue(data: Data(body.utf8))
        let ping = Ping.request()
        let context = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await context.value

        #expect(log.messages.contains { $0.contains("Unexpected message received by client") })
        await client.disconnect()
    }

    @Test("A batch with non-object elements still delivers valid sibling responses")
    func batchWithNonObjectElementDeliversValidSiblings() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-non-object") { _ in log })
        let client = try await connect(transport)
        let realContext = try await client.send(ServerResult.request(id: "real"))

        await transport.queue(
            data: Data(#"[1,"text",null,{"jsonrpc":"2.0","id":"real","result":{"ok":true}}]"#.utf8))
        #expect(try await realContext.value == ["ok": true])
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        await client.disconnect()
    }

    @Test("A malformed request reusing a pending id inside a batch does not fail the pending request")
    func batchWithMalformedRequestReusingPendingIDDoesNotFailRequest() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-malformed-req") { _ in log })
        let client = try await connect(transport)
        let realContext = try await client.send(ServerResult.request(id: "real"))

        await transport.queue(data: Data(#"[{"jsonrpc":"1.0","id":"real","method":"ping"}]"#.utf8))
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"real","result":{"ok":true}}"#.utf8))
        #expect(try await realContext.value == ["ok": true])
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        await client.disconnect()
    }

    @Test("A large primitive array batch is discarded without affecting pending requests")
    func largePrimitiveArrayBatchIsDiscarded() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-large") { _ in log })
        let client = try await connect(transport)

        let body = "[" + Array(repeating: "1", count: 10_000).joined(separator: ",") + "]"
        await transport.queue(data: Data(body.utf8))

        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        await client.disconnect()
    }

    @Test(
        "A batch with both a valid and invalid answer for the same id does not park a duplicate error",
        arguments: [
            #"[{"jsonrpc":"2.0","id":"real","result":{"content":[]}},{"jsonrpc":"2.0","id":"real","error":{"message":"missing code"}}]"#,
            #"[{"jsonrpc":"2.0","id":"real","error":{"message":"missing code"}},{"jsonrpc":"2.0","id":"real","result":{"content":[]}}]"#,
        ])
    func batchWithValidAndInvalidAnswerForSameIDDoesNotParkDuplicateError(_ batch: String) async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-dup-id") { _ in log })
        let client = try await connect(transport)

        let (progressEntered, enterProgress) = AsyncStream<Void>.makeStream()
        let (releaseProgress, allowProgress) = AsyncStream<Void>.makeStream()
        defer { allowProgress.finish() }
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            enterProgress.yield()
            for await _ in releaseProgress { break }
        }

        let context = try await client.send(
            CallTool.request(.init(name: "work", meta: Metadata(progressToken: .string("tok"))), id: "real"))

        await transport.queue(
            data: Data(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok","progress":1}}"#
                    .utf8))
        for await _ in progressEntered { break }

        await transport.queue(data: Data(batch.utf8))

        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value

        allowProgress.yield()
        allowProgress.finish()

        let result = try await context.value
        #expect(result.content.isEmpty)
        await client.disconnect()
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        #expect(!log.messages.contains { $0.contains("Attempted to handle response for already removed request") })
    }

    @Test("A batch with duplicate invalid answers for the same id fails the request once")
    func batchWithDuplicateInvalidAnswersForSameIDDeliversSingleError() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-dup-invalid") { _ in log })
        let client = try await connect(transport)

        let (progressEntered, enterProgress) = AsyncStream<Void>.makeStream()
        let (releaseProgress, allowProgress) = AsyncStream<Void>.makeStream()
        defer { allowProgress.finish() }
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            enterProgress.yield()
            for await _ in releaseProgress { break }
        }

        let context = try await client.send(
            CallTool.request(.init(name: "work", meta: Metadata(progressToken: .string("tok"))), id: "real"))

        await transport.queue(
            data: Data(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok","progress":1}}"#
                    .utf8))
        for await _ in progressEntered { break }

        await transport.queue(
            data: Data(
                #"[{"jsonrpc":"2.0","id":"real","error":{"message":"missing code 1"}},{"jsonrpc":"2.0","id":"real","error":{"message":"missing code 2"}}]"#
                    .utf8))

        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value

        allowProgress.yield()
        allowProgress.finish()

        await #expect(throws: MCPError.internalError("The server sent an invalid response")) {
            try await context.value
        }
        await client.disconnect()
        #expect(log.messages.contains { $0.contains("Malformed or unexpected elements in batch received by client") })
        #expect(!log.messages.contains { $0.contains("Attempted to handle response for already removed request") })
    }

    @Test("A batch collapses null-id errors, unknown ids, and duplicate valid responses")
    func batchCollapsesNullIDUnknownIDAndDuplicateValidResponses() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-bounds") { _ in log })
        let client = try await connect(transport)

        let (progressEntered, enterProgress) = AsyncStream<Void>.makeStream()
        let (releaseProgress, allowProgress) = AsyncStream<Void>.makeStream()
        defer { allowProgress.finish() }
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            enterProgress.yield()
            for await _ in releaseProgress { break }
        }

        let context = try await client.send(
            CallTool.request(.init(name: "work", meta: Metadata(progressToken: .string("tok"))), id: "real"))

        await transport.queue(
            data: Data(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok","progress":1}}"#
                    .utf8))
        for await _ in progressEntered { break }

        let items = [
            #"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"err1"}}"#,
            #"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"err2"}}"#,
            #"{"jsonrpc":"2.0","id":"unknown-1","result":{}}"#,
            #"{"jsonrpc":"2.0","id":"unknown-2","result":{}}"#,
            #"{"jsonrpc":"2.0","id":"real","result":{"content":[{"type":"text","text":"first"}]}}"#,
            #"{"jsonrpc":"2.0","id":"real","result":{"content":[{"type":"text","text":"second"}]}}"#,
        ]
        await transport.queue(data: Data(("[" + items.joined(separator: ",") + "]").utf8))

        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value

        allowProgress.yield()
        allowProgress.finish()

        let result = try await context.value
        #expect(result.content == [.text("first")])
        await client.disconnect()
        #expect(log.messages.filter { $0.contains("Received response with null ID") }.count == 1)
        #expect(log.messages.filter { $0.contains("Ignored unmatched or duplicate batch response(s)") }.count == 1)
        #expect(!log.messages.contains { $0.contains("Attempted to handle response for already removed request") })
    }

    @Test("A UTF-8 BOM-prefixed batch response is decoded and delivered")
    func bomPrefixedBatchResponseIsDelivered() async throws {
        let log = CapturingLogHandler()
        let transport = MockTransport(logger: Logger(label: "mcp.test.batch-bom") { _ in log })
        let client = try await connect(transport)
        let realContext = try await client.send(ServerResult.request(id: "real"))

        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(contentsOf: #" [{"jsonrpc":"2.0","id":"real","result":{"ok":true}}]"#.utf8)
        await transport.queue(data: data)

        let ping = Ping.request()
        let pingContext = try await client.send(ping)
        try await transport.queue(response: Ping.response(id: ping.id))
        _ = try await pingContext.value

        if log.messages.contains(where: { $0.contains("Unexpected message received by client") }) {
            await client.disconnect()
            Issue.record("Expected BOM-prefixed batch response to decode without logging unexpected message")
            return
        }
        #expect(try await realContext.value == ["ok": true])
        await client.disconnect()
    }
}

@Suite("Client handler names", .timeLimit(.minutes(2)))
struct ClientHandlerNameTests {
    // "Kelvin" and "\u{212A}elvin" (KELVIN SIGN): equal as Swift strings,
    // different method names on the wire.
    private enum KelvinRun: MCP.Method {
        static let name = "Kelvin/run"
    }

    private struct KelvinNote: MCP.Notification {
        static let name = "notifications/Kelvin"
        struct Parameters: Hashable, Codable, Sendable { let tag: String }
    }

    /// A handshake client connected to `transport`, which answers initialize.
    private func connect(_ client: Client, _ transport: MockTransport) async throws {
        let answer = Task {
            try await transport.waitForSentMessages()
            let data = try #require(await transport.sentMessages.last?.data(using: .utf8))
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake, capabilities: .init(),
                        serverInfo: .init(name: "s", version: "1"), instructions: nil)))
        }
        _ = try await client.connect(transport: transport)
        try await answer.value
    }

    @Test("A request handler answers only its method's exact name, not a canonically equivalent one")
    func methodHandlersMatchExactly() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        await client.setHandler(for: KelvinRun.self) { _, _ in Empty() }
        try await connect(client, transport)
        let before = await transport.sentMessages.count

        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"sign","method":"\u212Aelvin/run"}"#.utf8))
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":"exact","method":"Kelvin/run"}"#.utf8))
        try await transport.waitForSentMessages(count: before + 2, timeout: .seconds(10))
        let sent = await transport.sentMessages
        let replies = try sent[before...].map { try JSONDecoder().decode(Value.self, from: Data($0.utf8)) }
        let sign = try #require(replies.first { $0.objectValue?["id"] == "sign" })
        let exact = try #require(replies.first { $0.objectValue?["id"] == "exact" })
        #expect(sign.objectValue?["error"]?.objectValue?["code"] == -32601, "\(sign)")
        #expect(exact.objectValue?["result"] != nil, "\(exact)")
        await client.disconnect()
    }

    @Test("A notification handler runs only for its exact name, not a canonically equivalent one")
    func notificationHandlersMatchExactly() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let notes = AsyncStream<String>.makeStream()
        await client.addNotificationHandler(for: KelvinNote.self) { message in notes.continuation.yield(message.params.tag) }
        try await connect(client, transport)

        // Notifications are handled in order, so the first one the handler
        // sees tells whether the other name reached it.
        await transport.queue(
            data: Data(#"{"jsonrpc":"2.0","method":"notifications/\u212Aelvin","params":{"tag":"sign"}}"#.utf8))
        await transport.queue(
            data: Data(#"{"jsonrpc":"2.0","method":"notifications/Kelvin","params":{"tag":"exact"}}"#.utf8))
        var iterator = notes.stream.makeAsyncIterator()
        #expect(await iterator.next() == "exact")
        await client.disconnect()
    }

    @Test("Client.HandlerContext.origin distinguishes .request, .inputRequest, and .taskInput")
    func clientHandlerContextOrigins() async throws {
        actor SeenContexts {
            var contexts: [Client.HandlerContext] = []
            func append(_ context: Client.HandlerContext) { contexts.append(context) }
        }

        // 1. Handshake server-to-client request -> .request(id)
        do {
            let seen = SeenContexts()
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: CallTool.self) { _, context in
                let result = try await context.requestElicitation(
                    message: "Name?",
                    meta: Metadata(fields: ["trace": .string("handshake-elicit")])
                )
                return .init(content: [.text(result.action.rawValue)])
            }
            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }

            let client = Client(
                info: .init(name: "c", version: "1"),
                capabilities: .init(elicitation: .init(form: .init())),
                configuration: .handshake
            )
            await client.setElicitationHandler { _, context in
                await seen.append(context)
                return .init(action: .accept, content: ["name": .string("Alice")])
            }
            _ = try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect() } }

            _ = try await client.callTool(name: "ask")
            let captured = await seen.contexts
            #expect(captured.count == 1)
            let ctx = try #require(captured.first)
            if case .request(let id) = ctx.origin {
                #expect(ctx.requestID == id)
            } else {
                Issue.record("Expected .request origin, got \(ctx.origin)")
            }
            #expect(ctx.protocolVersion == Version.v2025_11_25)
            #expect(ctx.meta?["trace"] == .string("handshake-elicit"))
        }

        // 2. 2026-07-28 input-required result -> .inputRequest(key:requestID:)
        do {
            let seen = SeenContexts()
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            await server.setHandler(for: CallTool.self) { params, _ in
                if params.inputResponses?["confirm"] != nil {
                    return .init(content: [.text("done")])
                }
                return .inputRequired(.requests([
                    "confirm": .elicitation(message: "Confirm?")
                ]))
            }
            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }

            let client = Client(
                info: .init(name: "c", version: "1"),
                capabilities: .init(elicitation: .init(form: .init()))
            )
            await client.setElicitationHandler { _, context in
                await seen.append(context)
                return .init(action: .accept, content: ["ok": .bool(true)])
            }
            _ = try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect() } }

            let handle = try await client.startToolCall(name: "mrtr")
            _ = try await handle.value
            let captured = await seen.contexts
            #expect(captured.count == 1)
            let ctx = try #require(captured.first)
            #expect(ctx.origin == .inputRequest(key: "confirm", requestID: handle.id))
            #expect(ctx.requestID == nil)
            #expect(ctx.protocolVersion == Version.v2026_07_28)
        }

        // 3. 2026-07-28 task input -> .taskInput(key:taskID:)
        do {
            let seen = SeenContexts()
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            await server.serveTasks()
            await server.setHandler(for: ListTools.self) { _, _ in
                .init(tools: [
                    Tool(
                        name: "job",
                        description: "Task job",
                        inputSchema: ["type": "object"],
                        execution: .init(taskSupport: .required)
                    )
                ])
            }
            await server.setHandler(for: CallTool.self) { _, context in
                try await context.runAsTask { task in
                    let responses = try await task.requestInput([
                        "approval": .elicitation(message: "Approve task?")
                    ])
                    let action = responses["approval"]?.elicitation?.action.rawValue ?? "none"
                    return .init(content: [.text(action)])
                }
            }
            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }

            let client = Client(
                info: .init(name: "c", version: "1"),
                capabilities: .init(elicitation: .init(form: .init())),
                configuration: .init(tasks: .init())
            )
            await client.setElicitationHandler { _, context in
                await seen.append(context)
                return .init(action: .accept, content: ["ok": .bool(true)])
            }
            _ = try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect() } }

            let result = try await client.callTool(name: "job")
            #expect(result.content == [.text("accept")])
            let captured = await seen.contexts
            #expect(captured.count == 1)
            let ctx = try #require(captured.first)
            if case .taskInput(let key, let taskID) = ctx.origin {
                #expect(key == "approval")
                #expect(!taskID.isEmpty)
            } else {
                Issue.record("Expected .taskInput origin, got \(ctx.origin)")
            }
            #expect(ctx.requestID == nil)
            #expect(ctx.protocolVersion == Version.v2026_07_28)
        }
    }

    @Test("Client.addNotificationHandler runs handlers in order, remove() is idempotent, and removing the last list-changed handler closes the 2026-07-28 listen stream")
    func clientNotificationHandlerOrderRemovalAndListenStream() async throws {
        actor OrderLog {
            var entries: [String] = []
            func append(_ entry: String) { entries.append(entry) }
        }

        let log = OrderLog()
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            info: .init(name: "s", version: "1"),
            capabilities: .init(tools: .init(listChanged: true))
        )
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(info: .init(name: "c", version: "1"))
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let first = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await log.append("first")
        }
        let second = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await log.append("second")
        }

        // Wait for the background subscriptions/listen stream to open.
        #expect(await eventually { await server.openSubscriptionCount == 1 })

        try await server.notify(ToolListChangedNotification.message())
        #expect(await eventually { await log.entries == ["first", "second"] })

        // Removing first keeps the listen stream open; calling remove() twice is a no-op.
        await first.remove()
        await first.remove()
        #expect(await server.openSubscriptionCount == 1)

        try await server.notify(ToolListChangedNotification.message())
        #expect(await eventually { await log.entries == ["first", "second", "second"] })

        // Removing the last list-changed handler closes the background listen stream.
        await second.remove()
        #expect(await eventually { await server.openSubscriptionCount == 0 })
    }
}

@Suite("Client connection state and waitUntilDisconnected", .timeLimit(.minutes(2)))
struct ClientConnectionStateTests {
    /// Whether a wait returned, rather than throwing or timing out.
    private static func returned(_ outcome: Outcome<Void>) -> Bool {
        if case .returned = outcome { return true }
        return false
    }

    @Test("connectionInfo and isConnected reflect connect, disconnect, and transport close")
    func connectionInfoLifecycle() async throws {
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        #expect(await client.connectionInfo == nil)
        #expect(await !client.isConnected)

        let first = EndableTransport(mode: .shared)
        let firstInfo = try await client.connect(transport: first)
        #expect(await client.connectionInfo == firstInfo)
        #expect(await client.isConnected)
        #expect(firstInfo.protocolVersion == Version.latestHandshake)
        #expect(firstInfo.serverInfo == Implementation(name: "TestServer", version: "1.0"))
        #expect(!firstInfo.isStateless)

        await client.disconnect()
        #expect(await client.connectionInfo == nil)
        #expect(await !client.isConnected)

        let second = EndableTransport(mode: .shared)
        let secondInfo = try await client.connect(transport: second)
        #expect(await client.connectionInfo == secondInfo)
        #expect(await client.isConnected)

        await second.finishStream()
        #expect(await eventually { await !client.isConnected })
        #expect(await client.connectionInfo == nil)
    }

    @Test("waitUntilDisconnected returns at once when not connected")
    func waitWhenNotConnectedReturnsAtOnce() async throws {
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        let beforeConnect = await outcome(within: .seconds(30)) { try await client.waitUntilDisconnected() }
        #expect(Self.returned(beforeConnect), "Got \(beforeConnect)")

        let transport = EndableTransport(mode: .shared)
        try await client.connect(transport: transport)
        await client.disconnect()

        let afterDisconnect = await outcome(within: .seconds(30)) { try await client.waitUntilDisconnected() }
        #expect(Self.returned(afterDisconnect), "Got \(afterDisconnect)")
    }

    @Test("disconnect() makes a waiter return, even when the stream never ends")
    func disconnectReturns() async throws {
        let transport = EndableTransport(mode: .shared, finishesStreamOnDisconnect: false)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: transport)
        let waiting = Task { try await client.waitUntilDisconnected() }
        #expect(await eventually { await client.disconnectWaiterCount == 1 })

        await client.disconnect()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(Self.returned(result), "Got \(result)")
        let later = await outcome(within: .seconds(30)) { try await client.waitUntilDisconnected() }
        #expect(Self.returned(later), "Got \(later)")
    }

    @Test("Ending the transport stream cleanly or with connectionClosed makes waitUntilDisconnected return")
    func streamCloseReturns() async throws {
        for error in [nil, MCPError.connectionClosed] as [(any Swift.Error)?] {
            let transport = EndableTransport(mode: .shared)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            try await client.connect(transport: transport)
            let waiting = Task { try await client.waitUntilDisconnected() }
            #expect(await eventually { await client.disconnectWaiterCount == 1 })

            await transport.finishStream(throwing: error)
            let result = await outcome(within: .seconds(30)) { try await waiting.value }
            #expect(Self.returned(result), "Got \(result)")
            #expect(await client.connectionInfo == nil)
            #expect(await !client.isConnected)
            let later = await outcome(within: .seconds(30)) { try await client.waitUntilDisconnected() }
            #expect(Self.returned(later), "Got \(later)")
            await client.disconnect()
        }
    }

    @Test("A non-connectionClosed transport stream error makes waitUntilDisconnected throw it")
    func streamErrorThrows() async throws {
        struct StreamFailure: Error {}

        // An MCPError is thrown as-is to every waiter.
        do {
            let transport = EndableTransport(mode: .shared)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            try await client.connect(transport: transport)
            let first = Task { try await client.waitUntilDisconnected() }
            let second = Task { try await client.waitUntilDisconnected() }
            #expect(await eventually { await client.disconnectWaiterCount == 2 })

            let failure = MCPError.transportError(Errno.connectionReset)
            await transport.finishStream(throwing: failure)
            for waiter in [first, second] {
                let result = await outcome(within: .seconds(30)) { try await waiter.value }
                #expect(result.mcpError == failure, "Got \(result)")
            }
            #expect(await client.connectionInfo == nil)
            #expect(await !client.isConnected)
            await client.disconnect()
        }

        // A non-MCPError is wrapped in MCPError.transportError.
        do {
            let transport = EndableTransport(mode: .shared)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            try await client.connect(transport: transport)
            let waiting = Task { try await client.waitUntilDisconnected() }
            #expect(await eventually { await client.disconnectWaiterCount == 1 })

            await transport.finishStream(throwing: StreamFailure())
            let result = await outcome(within: .seconds(30)) { try await waiting.value }
            #expect(result.mcpError == .transportError(StreamFailure()), "Got \(result)")
            await client.disconnect()
        }
    }

    @Test("A cancelled waiter keeps waiting until the connection ends, and gets the connection's outcome")
    func cancelledWaiterKeepsWaiting() async throws {
        let transport = EndableTransport(mode: .shared)
        let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await client.connect(transport: transport)
        let waiting = Task { try await client.waitUntilDisconnected() }
        #expect(await eventually { await client.disconnectWaiterCount == 1 })
        // A caller already cancelled when it calls waits too.
        let cancelledFirst = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await client.waitUntilDisconnected()
        }
        #expect(await eventually { await client.disconnectWaiterCount == 2 })

        waiting.cancel()
        let early = await outcome(within: .milliseconds(250)) { try await waiting.value }
        #expect(early.didTimeOut, "Got \(early)")
        #expect(await client.disconnectWaiterCount == 2)

        await transport.finishStream(throwing: MCPError.internalError("later"))
        for waiter in [waiting, cancelledFirst] {
            let result = await outcome(within: .seconds(30)) { try await waiter.value }
            #expect(result.mcpError == .internalError("later"), "Got \(result)")
        }
        await client.disconnect()
    }
}

@Suite("Client direct request conveniences", .timeLimit(.minutes(2)))
struct ClientDirectRequestConvenienceTests {
    private actor MetaRecorder {
        var metas: [Metadata?] = []
        func record(_ meta: Metadata?) { metas.append(meta) }
    }

    private actor CancellationSignal {
        private(set) var started = false
        private(set) var cancelled = false

        func markStarted() { started = true }
        func markCancelled() { cancelled = true }
    }

    private actor ReleaseSignal {
        private(set) var isReleased = false
        func release() { isReleased = true }
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @Sendable () async -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    @Test("discoverServer returns live server metadata and forwards request meta")
    func discoverServerReturnsLiveResult() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let recorder = MetaRecorder()
        let server = Server(
            name: "discover-test",
            version: "2.3.4",
            instructions: "Use wisely.",
            capabilities: [.tools]
        )
        await server.setHandler(for: DiscoverServer.self) { _, context in
            await recorder.record(context.meta)
            return DiscoverServer.Result(
                supportedVersions: Version.stateless + Version.handshake,
                capabilities: [.tools],
                instructions: "Use wisely."
            )
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(name: "c", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let live = try await client.discoverServer(meta: ["com.example/trace": "abc-123"])
        #expect(live.supportedVersions == Version.stateless + Version.handshake)
        #expect(live.capabilities.tools != nil)
        #expect(live.instructions == "Use wisely.")
        let lastMeta = await recorder.metas.last ?? nil
        #expect(lastMeta?["com.example/trace"] == "abc-123")
    }

    @Test("perform awaits a raw request directly and cancels in-flight work on task cancellation")
    func performAwaitsAndCancels() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let signal = CancellationSignal()
        let server = Server(name: "perform-test", version: "1.0.0", capabilities: [.tools])
        await server.setHandler(for: CallTool.self) { params, _ in
            if params.name == "wait" {
                await signal.markStarted()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch is CancellationError {
                    await signal.markCancelled()
                    throw CancellationError()
                }
            }
            return .text("echo:\(params.arguments?["v"]?.stringValue ?? "")")
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(name: "c", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let result = try await client.perform(
            CallTool.request(.init(name: "echo", arguments: ["v": "hello"]))
        )
        #expect(result.content.compactMap(\.textValue) == ["echo:hello"])
        #expect(!result.isError)

        let inFlight = Task {
            try await client.perform(CallTool.request(.init(name: "wait")))
        }
        #expect(try await waitUntil { await signal.started })
        inFlight.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await inFlight.value
        }
        #expect(try await waitUntil { await signal.cancelled })
    }

    @Test("submitToolCall distinguishes inline completion from non-blocking server-created tasks")
    func submitToolCallInlineAndTask() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let releaseSlowTask = ReleaseSignal()
        defer { Task { await releaseSlowTask.release() } }

        let server = Server(name: "submit-test", version: "1.0.0", capabilities: [.tools])
        await server.serveTasks()
        await server.setHandler(for: ListTools.self) { _, _ in
            [
                Tool(name: "quick", description: "Inline", inputSchema: ["type": "object"]),
                Tool(
                    name: "slow",
                    description: "Task",
                    inputSchema: ["type": "object"],
                    execution: .taskRequired
                ),
            ]
        }
        await server.setHandler(for: CallTool.self) { params, context in
            if params.name == "slow" {
                return try await context.runAsTask { _ in
                    let deadline = ContinuousClock.now + .seconds(10)
                    while !(await releaseSlowTask.isReleased) {
                        if ContinuousClock.now >= deadline {
                            throw MCPError.internalError("Timed out waiting to release slow task")
                        }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    return .text("task-done")
                }
            }
            return .text("inline-done")
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            name: "c",
            version: "1.0.0",
            configuration: [.tasks]
        )
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        // Inline tool returns .completed and resolves via submission.result()
        let inlineSubmission = try await client.submitToolCall(name: "quick")
        guard case .completed(let inlineResult) = inlineSubmission else {
            Issue.record("Expected .completed for inline tool")
            return
        }
        #expect(inlineResult.content.compactMap(\.textValue) == ["inline-done"])
        #expect(!inlineResult.isError)
        #expect(try await inlineSubmission.result() == inlineResult)

        // Task-backed tool returns .task(handle) before the background task completes
        let taskSubmission = try await client.submitToolCall(name: "slow")
        guard case .task(let handle) = taskSubmission else {
            Issue.record("Expected .task for task-backed tool")
            return
        }
        #expect(!handle.id.isEmpty)
        #expect(try await handle.snapshot().status == .working)

        await releaseSlowTask.release()
        let taskResult = try await taskSubmission.result()
        #expect(taskResult.content.compactMap(\.textValue) == ["task-done"])
        #expect(!taskResult.isError)
    }

    @Test("submitToolCall throws invalidRequest on input-required results when multiRoundTrip is disabled")
    func submitToolCallRejectsInputRequiredWhenMultiRoundTripDisabled() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(name: "mrtr-test", version: "1.0.0", capabilities: [.tools])
        await server.setHandler(for: CallTool.self) { _, _ in
            .inputRequired(
                .requests(
                    ["confirm": .elicitation(message: "Proceed?")],
                    requestState: "state-1"
                )
            )
        }
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            name: "c",
            version: "1.0.0",
            capabilities: [.elicitation],
            configuration: [.multiRoundTrip(.disabled)]
        )
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        await #expect(
            throws: MCPError.invalidRequest(
                "tools/call requires input; enable Configuration.multiRoundTrip or use send(_:)")
        ) {
            _ = try await client.submitToolCall(name: "confirm")
        }
    }

    @Test("submitToolCall enforces tools capability client-side in strict mode")
    func submitToolCallStrictCapabilityCheck() async throws {
        let transport = MockTransport()
        let client = Client(name: "c", version: "1.0.0", configuration: [.strict, .handshake])

        let initTask = Task {
            try await transport.waitForSentMessages()
            if let lastMessage = await transport.sentMessages.last,
                let data = lastMessage.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Initialize>.self, from: data)
            {
                let response = Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake,
                        capabilities: .init(),
                        serverInfo: .init(name: "no-tools", version: "1.0.0"),
                        instructions: nil
                    )
                )
                try await transport.queue(response: response)
            }
        }
        try await client.connect(transport: transport)
        initTask.cancel()
        defer { Task { await client.disconnect() } }

        let sentBefore = await transport.sentMessages.count
        await #expect(throws: MCPError.methodNotFound("Tools is not supported by the server")) {
            _ = try await client.submitToolCall(name: "anything")
        }
        // Strict capability check must fail locally before sending tools/call.
        #expect(await transport.sentMessages.count == sentBefore)
    }
}
