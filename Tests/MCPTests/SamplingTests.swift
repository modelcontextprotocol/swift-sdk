import Logging
import Testing

import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import class Foundation.JSONSerialization
import struct Foundation.Data

@testable import MCP

// The deprecated values (SEP-2596), read as the wire carries them.
private let thisServer = Sampling.ContextInclusion(rawValue: "thisServer")!
private let allServers = Sampling.ContextInclusion(rawValue: "allServers")!

@Suite("Sampling Tests")
struct SamplingTests {
    @Test("Sampling.Message encoding and decoding")
    func testSamplingMessageCoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // Test text content
        let textMessage: Sampling.Message = .user("Hello, world!")

        let textData = try encoder.encode(textMessage)
        let decodedTextMessage = try decoder.decode(Sampling.Message.self, from: textData)

        #expect(decodedTextMessage.role == .user)
        if case .single(.text(let text, _, _)) = decodedTextMessage.content {
            #expect(text == "Hello, world!")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test image content
        let imageMessage: Sampling.Message = .assistant(
            .image(Data("image bytes".utf8), mimeType: "image/png"))

        let imageData = try encoder.encode(imageMessage)
        let decodedImageMessage = try decoder.decode(Sampling.Message.self, from: imageData)

        #expect(decodedImageMessage.role == .assistant)
        if case .single(.image(let data, let mimeType, _, _)) = decodedImageMessage.content {
            #expect(data == Data("image bytes".utf8))
            #expect(mimeType == "image/png")
        } else {
            #expect(Bool(false), "Expected image content")
        }
    }

    @Test("ModelPreferences encoding and decoding")
    func testModelPreferencesCoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let preferences = Sampling.ModelPreferences(
            hints: [
                Sampling.ModelPreferences.Hint(name: "claude-4"),
                Sampling.ModelPreferences.Hint(name: "gpt-4.1"),
            ],
            costPriority: 0.8,
            speedPriority: 0.3,
            intelligencePriority: 0.9
        )

        let data = try encoder.encode(preferences)
        let decoded = try decoder.decode(Sampling.ModelPreferences.self, from: data)

        #expect(decoded.hints?.count == 2)
        #expect(decoded.hints?[0].name == "claude-4")
        #expect(decoded.hints?[1].name == "gpt-4.1")
        #expect(decoded.costPriority?.doubleValue == 0.8)
        #expect(decoded.speedPriority?.doubleValue == 0.3)
        #expect(decoded.intelligencePriority?.doubleValue == 0.9)
    }

    @Test("ContextInclusion encoding and decoding")
    func testContextInclusionCoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let contexts: [Sampling.ContextInclusion] = [.none, thisServer, allServers]

        for context in contexts {
            let data = try encoder.encode(context)
            let decoded = try decoder.decode(Sampling.ContextInclusion.self, from: data)
            #expect(decoded == context)
        }
    }

    @Test("StopReason encoding and decoding")
    func testStopReasonCoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let reasons: [Sampling.StopReason] = [.endTurn, .stopSequence, .maxTokens]

        for reason in reasons {
            let data = try encoder.encode(reason)
            let decoded = try decoder.decode(Sampling.StopReason.self, from: data)
            #expect(decoded == reason)
        }
    }

    @Test("CreateMessage request parameters")
    func testCreateMessageParameters() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let messages: [Sampling.Message] = [
            .user("What is the weather like?"),
            .assistant("I need to check the weather for you."),
        ]

        let modelPreferences = Sampling.ModelPreferences(
            hints: [Sampling.ModelPreferences.Hint(name: "claude-4-sonnet")],
            costPriority: 0.5,
            speedPriority: 0.7,
            intelligencePriority: 0.9
        )

        let parameters = CreateSamplingMessage.Parameters(
            messages: messages,
            maxTokens: 150,
            modelPreferences: modelPreferences,
            systemPrompt: "You are a helpful weather assistant.",
            includeContext: thisServer,
            temperature: 0.7,
            stopSequences: ["END", "STOP"],
            meta: Metadata(fields: ["provider": "test"])
        )

        let data = try encoder.encode(parameters)
        let decoded = try decoder.decode(CreateSamplingMessage.Parameters.self, from: data)

        #expect(decoded.messages.count == 2)
        #expect(decoded.messages[0].role == .user)
        #expect(decoded.systemPrompt == "You are a helpful weather assistant.")
        #expect(decoded.includeContext == thisServer)
        #expect(decoded.temperature == 0.7)
        #expect(decoded.maxTokens == 150)
        #expect(decoded.stopSequences?.count == 2)
        #expect(decoded.stopSequences?[0] == "END")
        #expect(decoded.stopSequences?[1] == "STOP")
        #expect(decoded.meta?["provider"]?.stringValue == "test")
    }

    @Test("CreateMessage result")
    func testCreateMessageResult() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let result = CreateSamplingMessage.Result(
            model: "claude-4-sonnet",
            role: .assistant,
            content: .text("The weather is sunny and 75°F."),
            stopReason: .endTurn
        )

        let data = try encoder.encode(result)
        let decoded = try decoder.decode(CreateSamplingMessage.Result.self, from: data)

        #expect(decoded.model == "claude-4-sonnet")
        #expect(decoded.stopReason == .endTurn)
        #expect(decoded.role == .assistant)

        if case .single(.text(let text, _, _)) = decoded.content {
            #expect(text == "The weather is sunny and 75°F.")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("CreateMessage request creation")
    func testCreateMessageRequest() throws {
        let messages: [Sampling.Message] = [
            .user("Hello")
        ]

        let request = CreateSamplingMessage.request(
            .init(
                messages: messages,
                maxTokens: 100
            )
        )

        #expect(request.method == "sampling/createMessage")
        #expect(request.params.messages.count == 1)
        #expect(request.params.maxTokens == 100)
    }

    @Test("Client capabilities include sampling")
    func testClientCapabilitiesIncludeSampling() throws {
        let capabilities = Client.Capabilities(
            sampling: .init()
        )

        #expect(capabilities.sampling != nil)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(capabilities)
        let decoded = try decoder.decode(Client.Capabilities.self, from: data)

        #expect(decoded.sampling != nil)
    }

    @Test("Client sampling handler registration")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testClientSamplingHandlerRegistration() async throws {
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        // Test that sampling handler can be registered
        let handlerClient = await client.withSamplingHandler { parameters in
            // Mock handler that returns a simple response
            return CreateSamplingMessage.Result(
                model: "test-model",
                role: .assistant,
                content: .text("Test response"),
                stopReason: .endTurn
            )
        }

        // Should return self for method chaining
        #expect(handlerClient === client)
    }

    @Test("Sampling message content JSON format")
    func testSamplingMessageContentJSONFormat() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        // Test text content JSON format
        let textContent: Sampling.Message.Content = .text("Hello")
        let textData = try encoder.encode(textContent)
        let textJSON = String(data: textData, encoding: .utf8)!

        #expect(textJSON.contains("\"type\":\"text\""))
        #expect(textJSON.contains("\"text\":\"Hello\""))

        // Test image content JSON format
        let imageContent: Sampling.Message.Content = .image(
            Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        let imageData = try encoder.encode(imageContent)
        let imageJSON = String(data: imageData, encoding: .utf8)!

        #expect(imageJSON.contains("\"type\":\"image\""))
        #expect(imageJSON.contains("\"data\":\"iVBORw==\""))
        #expect(imageJSON.contains("\"mimeType\":\"image\\/png\""))
    }

    @Test("UnitInterval in Sampling.ModelPreferences")
    func testUnitIntervalInModelPreferences() throws {
        // Test that UnitInterval validation works in Sampling.ModelPreferences
        let validPreferences = Sampling.ModelPreferences(
            costPriority: 0.5,
            speedPriority: 1.0,
            intelligencePriority: 0.0
        )

        #expect(validPreferences.costPriority?.doubleValue == 0.5)
        #expect(validPreferences.speedPriority?.doubleValue == 1.0)
        #expect(validPreferences.intelligencePriority?.doubleValue == 0.0)

        // Test JSON encoding/decoding preserves UnitInterval constraints
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(validPreferences)
        let decoded = try decoder.decode(Sampling.ModelPreferences.self, from: data)

        #expect(decoded.costPriority?.doubleValue == 0.5)
        #expect(decoded.speedPriority?.doubleValue == 1.0)
        #expect(decoded.intelligencePriority?.doubleValue == 0.0)
    }

    @Test("Message factory methods")
    func testMessageFactoryMethods() throws {
        // Test user message factory method
        let userMessage: Sampling.Message = .user("Hello, world!")
        #expect(userMessage.role == .user)
        if case .single(.text(let text, _, _)) = userMessage.content {
            #expect(text == "Hello, world!")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test assistant message factory method
        let assistantMessage: Sampling.Message = .assistant("Hi there!")
        #expect(assistantMessage.role == .assistant)
        if case .single(.text(let text, _, _)) = assistantMessage.content {
            #expect(text == "Hi there!")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test with image content
        let imageMessage: Sampling.Message = .user(
            .image(Data("image bytes".utf8), mimeType: "image/png"))
        #expect(imageMessage.role == .user)
        if case .single(.image(let data, let mimeType, _, _)) = imageMessage.content {
            #expect(data == Data("image bytes".utf8))
            #expect(mimeType == "image/png")
        } else {
            #expect(Bool(false), "Expected image content")
        }
    }

    @Test("Content ExpressibleByStringLiteral")
    func testContentExpressibleByStringLiteral() throws {
        // Test string literal assignment
        let content: Sampling.Message.Content = "Hello from string literal"

        if case .single(.text(let text, _, _)) = content {
            #expect(text == "Hello from string literal")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in message creation
        let message: Sampling.Message = .user("Direct string literal")
        if case .single(.text(let text, _, _)) = message.content {
            #expect(text == "Direct string literal")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in array context
        let messages: [Sampling.Message] = [
            .user("First message"),
            .assistant("Second message"),
            .user("Third message"),
        ]

        #expect(messages.count == 3)
        #expect(messages[0].role == .user)
        #expect(messages[1].role == .assistant)
        #expect(messages[2].role == .user)
    }

    @Test("Content ExpressibleByStringInterpolation")
    func testContentExpressibleByStringInterpolation() throws {
        let userName = "Alice"
        let temperature = 72
        let location = "San Francisco"

        // Test string interpolation
        let content: Sampling.Message.Content =
            "Hello \(userName), the temperature in \(location) is \(temperature)°F"

        if case .single(.text(let text, _, _)) = content {
            #expect(text == "Hello Alice, the temperature in San Francisco is 72°F")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in message creation with interpolation
        let message = Sampling.Message.user(
            "Welcome \(userName)! Today's weather in \(location) is \(temperature)°F")
        if case .single(.text(let text, _, _)) = message.content {
            #expect(text == "Welcome Alice! Today's weather in San Francisco is 72°F")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test complex interpolation
        let items = ["apples", "bananas", "oranges"]
        let count = items.count
        let listMessage: Sampling.Message = .assistant(
            "You have \(count) items: \(items.joined(separator: ", "))")

        if case .single(.text(let text, _, _)) = listMessage.content {
            #expect(text == "You have 3 items: apples, bananas, oranges")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("Message factory methods with string interpolation")
    func testMessageFactoryMethodsWithStringInterpolation() throws {
        let customerName = "Bob"
        let orderNumber = "ORD-12345"
        let issueType = "delivery delay"

        // Test user message with interpolation
        let userMessage: Sampling.Message = .user(
            "Hi, I'm \(customerName) and I have an issue with order \(orderNumber)")
        #expect(userMessage.role == .user)
        if case .single(.text(let text, _, _)) = userMessage.content {
            #expect(text == "Hi, I'm Bob and I have an issue with order ORD-12345")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test assistant message with interpolation
        let assistantMessage: Sampling.Message = .assistant(
            "Hello \(customerName), I can help you with your \(issueType) issue for order \(orderNumber)"
        )
        #expect(assistantMessage.role == .assistant)
        if case .single(.text(let text, _, _)) = assistantMessage.content {
            #expect(
                text
                    == "Hello Bob, I can help you with your delivery delay issue for order ORD-12345"
            )
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in conversation array
        let conversation: [Sampling.Message] = [
            .user("Hello, I'm \(customerName)"),
            .assistant("Hi \(customerName), how can I help you today?"),
            .user("I have an issue with order \(orderNumber) - it's a \(issueType)"),
            .assistant(
                "I understand you're experiencing a \(issueType) with order \(orderNumber). Let me look into that for you."
            ),
        ]

        #expect(conversation.count == 4)

        // Verify interpolated content
        if case .single(.text(let text, _, _)) = conversation[2].content {
            #expect(text == "I have an issue with order ORD-12345 - it's a delivery delay")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("Ergonomic API usage patterns")
    func testErgonomicAPIUsagePatterns() throws {
        // Test various ergonomic usage patterns enabled by the new API

        // Pattern 1: Simple conversation
        let simpleConversation: [Sampling.Message] = [
            .user("What's the weather like?"),
            .assistant("I'd be happy to help you check the weather!"),
            .user("Thanks!"),
        ]
        #expect(simpleConversation.count == 3)

        // Pattern 2: Dynamic content with interpolation
        let productName = "Smart Thermostat"
        let price = 199.99
        let discount = 20

        let salesConversation: [Sampling.Message] = [
            .user("Tell me about the \(productName)"),
            .assistant("The \(productName) is priced at $\(String(format: "%.2f", price))"),
            .user("Do you have any discounts?"),
            .assistant(
                "Yes! We currently have a \(discount)% discount, bringing the price to $\(String(format: "%.2f", price * (1.0 - Double(discount)/100.0)))"
            ),
        ]
        #expect(salesConversation.count == 4)

        // Pattern 3: Mixed content types
        let mixedContent: [Sampling.Message] = [
            .user("Can you analyze this image?"),
            .assistant(.image(Data("analysis_chart_data".utf8), mimeType: "image/png")),
            .user("What does it show?"),
            .assistant("The chart shows a clear upward trend in sales."),
        ]
        #expect(mixedContent.count == 4)

        // Verify content types
        if case .single(.text) = mixedContent[0].content,
            case .single(.image) = mixedContent[1].content,
            case .single(.text) = mixedContent[2].content,
            case .single(.text) = mixedContent[3].content
        {
            // All content types are correct
        } else {
            #expect(Bool(false), "Content types don't match expected pattern")
        }

        // Pattern 4: Encoding/decoding still works
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(simpleConversation)
        let decoded = try decoder.decode([Sampling.Message].self, from: data)

        #expect(decoded.count == 3)
        #expect(decoded[0].role == .user)
        #expect(decoded[1].role == .assistant)
        #expect(decoded[2].role == .user)
    }
}

@Suite("Sampling Integration Tests")
struct SamplingIntegrationTests {

    @Test
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testSamplingHandlerRegistration() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "SamplingHandlerTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "SamplingHandlerTestClient", version: "1.0"),
            configuration: .handshake
        )

        nonisolated(unsafe) var handlerCalled = false

        // Register sampling handler
        await client.withSamplingHandler { parameters in
            handlerCalled = true
            #expect(parameters.messages.count == 1)

            // Mock LLM response
            return CreateSamplingMessage.Result(
                model: "test-model-v1",
                role: .assistant,
                content: .text("This is a test completion from the mock LLM."),
                stopReason: .endTurn
            )
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Test that the handler actually gets called
        let messages: [Sampling.Message] = [.user("Test")]
        let result = try await server.requestSampling(messages: messages, maxTokens: 100)

        #expect(handlerCalled, "Sampling handler should have been called")
        #expect(result.model == "test-model-v1")
        #expect(result.stopReason == .endTurn)

        await server.stop()
        await client.disconnect()
    }

    @Test
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testServerSamplingRequestAPI() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "SamplingRequestTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "SamplingTestClient", version: "1.0"),
            configuration: .init(protocolMode: .handshake, maximumContextInclusion: allServers)
        )

        // Register sampling handler on client to respond to server's request
        let responseContentString = "Based on the analysis, sales show strong growth through Q3 with Q4 stabilization."
        await client.withSamplingHandler { parameters in
            // Verify the request parameters were passed correctly
            #expect(parameters.messages.count == 3)
            #expect(parameters.systemPrompt == "You are a business analyst expert.")
            #expect(parameters.includeContext == thisServer)
            #expect(parameters.temperature == 0.7)
            #expect(parameters.maxTokens == 500)
            #expect(parameters.stopSequences?.count == 2)
            #expect(parameters.meta?["requestId"]?.stringValue == "test-123")

            // Return mock LLM response
            return CreateSamplingMessage.Result(
                model: "claude-4-sonnet",
                role: .assistant,
                content: .text(responseContentString),
                stopReason: .endTurn
            )
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Test sampling request with comprehensive parameters
        let messages: [Sampling.Message] = [
            .user("Analyze the following data and provide insights:"),
            .user("Sales data: Q1: $100k, Q2: $150k, Q3: $200k, Q4: $180k"),
            .user("Marketing data: Q1: $50k, Q2: $75k, Q3: $100k, Q4: $90k"),
        ]

        let modelPreferences = Sampling.ModelPreferences(
            hints: [
                Sampling.ModelPreferences.Hint(name: "claude-4-sonnet"),
                Sampling.ModelPreferences.Hint(name: "gpt-4.1"),
            ],
            costPriority: 0.3,
            speedPriority: 0.7,
            intelligencePriority: 0.9
        )

        // Test that the API works end-to-end
        let result = try await server.requestSampling(
            messages: messages,
            modelPreferences: modelPreferences,
            systemPrompt: "You are a business analyst expert.",
            includeContext: thisServer,
            temperature: 0.7,
            maxTokens: 500,
            stopSequences: ["END_ANALYSIS", "\n\n---"],
            meta: Metadata(fields: [
                "requestId": "test-123",
                "priority": "high",
                "department": "analytics",
            ])
        )

        // Verify the response
        #expect(result.model == "claude-4-sonnet")
        #expect(result.stopReason == .endTurn)
        #expect(result.role == .assistant)
        if case .single(.text(let text, _, _)) = result.content {
            #expect(text == responseContentString)
        } else {
            Issue.record("Expected text content")
        }

        await server.stop()
        await client.disconnect()
    }

    @Test
    func testSamplingMessageTypes() async throws {
        // Test comprehensive message content types
        let textMessage: Sampling.Message = .user("What do you see in this data?")

        let imageMessage: Sampling.Message = .user(
            .image(
                Data(
                    base64Encoded:
                        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="
                )!,
                mimeType: "image/png"
            ))

        // Test encoding/decoding of different message types
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // Test text message
        let textData = try encoder.encode(textMessage)
        let decodedTextMessage = try decoder.decode(Sampling.Message.self, from: textData)
        #expect(decodedTextMessage == textMessage)

        // Test image message
        let imageData = try encoder.encode(imageMessage)
        let decodedImageMessage = try decoder.decode(Sampling.Message.self, from: imageData)
        #expect(decodedImageMessage == imageMessage)
    }

    @Test
    func testSamplingResultTypes() async throws {
        // Test different result content types and stop reasons
        let textResult = CreateSamplingMessage.Result(
            model: "claude-4-sonnet",
            role: .assistant,
            content: .text(
                "Based on the sales data analysis, I can see a strong upward trend through Q3, with a slight decline in Q4. This suggests seasonal factors or market saturation."
            ),
            stopReason: .endTurn
        )

        let imageResult = CreateSamplingMessage.Result(
            model: "dall-e-3",
            role: .assistant,
            content: .image(
                Data("generated chart".utf8),
                mimeType: "image/png"
            ),
            stopReason: .maxTokens
        )

        let stopSequenceResult = CreateSamplingMessage.Result(
            model: "gpt-4.1",
            role: .assistant,
            content: .text("Analysis complete.\nEND_ANALYSIS"),
            stopReason: .stopSequence
        )

        // Test encoding/decoding of different result types
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // Test text result
        let textData = try encoder.encode(textResult)
        let decodedTextResult = try decoder.decode(
            CreateSamplingMessage.Result.self, from: textData
        )
        #expect(decodedTextResult == textResult)

        // Test image result
        let imageData = try encoder.encode(imageResult)
        let decodedImageResult = try decoder.decode(
            CreateSamplingMessage.Result.self, from: imageData
        )
        #expect(decodedImageResult == imageResult)

        // Test stop sequence result
        let stopData = try encoder.encode(stopSequenceResult)
        let decodedStopResult = try decoder.decode(
            CreateSamplingMessage.Result.self, from: stopData
        )
        #expect(decodedStopResult == stopSequenceResult)
    }

    @Test
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testSamplingErrorHandling() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "ErrorTestServer", version: "1.0")
        )

        // Client WITHOUT sampling capability
        let client = Client(
            info: .init(name: "ErrorTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Test sampling request - should fail because client doesn't support sampling
        let messages: [Sampling.Message] = [
            .user("Test message")
        ]

        await #expect(throws: MCPError.self) {
            _ = try await server.requestSampling(
                messages: messages,
                maxTokens: 100
            )
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode succeeds when client declares sampling capability")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testSamplingStrictCapabilitiesSuccess() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "StrictTestServer", version: "1.0"),
            configuration: .strict
        )

        let client = Client(
            info: .init(name: "StrictTestClient", version: "1.0"),
            capabilities: .init(sampling: .init()),
            configuration: .strictHandshake
        )

        // Register sampling handler
        await client.withSamplingHandler { _ in
            CreateSamplingMessage.Result(
                model: "test-model",
                role: .assistant,
                content: .text("Strict mode success"),
                stopReason: .endTurn
            )
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should succeed because client declares sampling capability
        let result = try await server.requestSampling(
            messages: [.user("Test message")],
            maxTokens: 100
        )

        #expect(result.model == "test-model")
        #expect(result.role == .assistant)
        if case .single(.text(let text, _, _)) = result.content {
            #expect(text == "Strict mode success")
        } else {
            Issue.record("Expected text content")
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode fails when client doesn't declare sampling capability")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testSamplingStrictCapabilitiesError() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "StrictTestServer", version: "1.0"),
            configuration: .strict
        )

        // Client WITHOUT sampling capability in strict mode
        let client = Client(
            info: .init(name: "StrictTestClient", version: "1.0"),
            capabilities: .init(),
            configuration: .strictHandshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should fail because client doesn't declare sampling capability in strict mode
        await #expect(throws: MCPError.self) {
            _ = try await server.requestSampling(
                messages: [.user("Test message")],
                maxTokens: 100
            )
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Non-strict mode succeeds even without client capability declaration")
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testSamplingNonStrictCapabilities() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "NonStrictTestServer", version: "1.0"),
            configuration: .default  // Non-strict mode
        )

        // Client WITHOUT sampling capability in non-strict mode
        let client = Client(
            info: .init(name: "NonStrictTestClient", version: "1.0"),
            capabilities: .init(),
            configuration: .handshake
        )

        // Register sampling handler anyway
        await client.withSamplingHandler { _ in
            CreateSamplingMessage.Result(
                model: "test-model",
                role: .assistant,
                content: .text("Non-strict mode success"),
                stopReason: .endTurn
            )
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should succeed because server is in non-strict mode
        let result = try await server.requestSampling(
            messages: [.user("Test message")],
            maxTokens: 100
        )

        #expect(result.model == "test-model")
        if case .single(.text(let text, _, _)) = result.content {
            #expect(text == "Non-strict mode success")
        } else {
            Issue.record("Expected text content")
        }

        await server.stop()
        await client.disconnect()
    }

    @Test
    func testSamplingParameterValidation() async throws {
        // Test parameter validation and edge cases
        let validMessages: [Sampling.Message] = [
            .user("Valid message")
        ]

        // Test with valid parameters
        let validParams = CreateSamplingMessage.Parameters(
            messages: validMessages,
            maxTokens: 100
        )
        #expect(validParams.messages.count == 1)
        #expect(validParams.maxTokens == 100)

        // Test with comprehensive parameters
        let comprehensiveParams = CreateSamplingMessage.Parameters(
            messages: validMessages,
            maxTokens: 500,
            modelPreferences: Sampling.ModelPreferences(
                hints: [Sampling.ModelPreferences.Hint(name: "claude-4")],
                costPriority: 0.5,
                speedPriority: 0.8,
                intelligencePriority: 0.9
            ),
            systemPrompt: "You are a helpful assistant.",
            includeContext: allServers,
            temperature: 0.7,
            stopSequences: ["STOP", "END"],
            meta: Metadata(fields: [
                "sessionId": "test-session-123",
                "userId": "user-456",
            ])
        )

        #expect(comprehensiveParams.messages.count == 1)
        #expect(comprehensiveParams.modelPreferences?.hints?.count == 1)
        #expect(comprehensiveParams.systemPrompt == "You are a helpful assistant.")
        #expect(comprehensiveParams.includeContext == allServers)
        #expect(comprehensiveParams.temperature == 0.7)
        #expect(comprehensiveParams.maxTokens == 500)
        #expect(comprehensiveParams.stopSequences?.count == 2)
        #expect(comprehensiveParams.meta?.fields.count == 2)

        // Test encoding/decoding of comprehensive parameters
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(comprehensiveParams)
        let decoded = try decoder.decode(CreateSamplingMessage.Parameters.self, from: data)

        #expect(decoded == comprehensiveParams)
    }

    @Test
    func testSamplingWorkflowScenarios() async throws {
        // Test realistic sampling workflow scenarios

        // Scenario 1: Data Analysis Request
        let dataAnalysisMessages: [Sampling.Message] = [
            .user("Please analyze the following customer feedback data:"),
            .user(
                """
                Feedback Summary:
                - 85% positive sentiment
                - Top complaints: shipping delays (12%), product quality (8%)
                - Top praise: customer service (45%), product features (40%)
                - NPS Score: 72
                """),
        ]

        let dataAnalysisParams = CreateSamplingMessage.Parameters(
            messages: dataAnalysisMessages,
            maxTokens: 400,
            modelPreferences: Sampling.ModelPreferences(
                hints: [Sampling.ModelPreferences.Hint(name: "claude-4-sonnet")],
                speedPriority: 0.3,
                intelligencePriority: 0.9
            ),
            systemPrompt: "You are an expert business analyst. Provide actionable insights.",
            includeContext: thisServer,
            temperature: 0.3,  // Lower temperature for analytical tasks
            stopSequences: ["---END---"],
            meta: Metadata(fields: ["analysisType": "customer-feedback"])
        )

        // Scenario 2: Creative Content Generation
        let creativeMessages: [Sampling.Message] = [
            .user(
                "Write a compelling product description for a new smart home device.")
        ]

        let creativeParams = CreateSamplingMessage.Parameters(
            messages: creativeMessages,
            maxTokens: 200,
            modelPreferences: Sampling.ModelPreferences(
                hints: [Sampling.ModelPreferences.Hint(name: "gpt-4.1")],
                costPriority: 0.4,
                speedPriority: 0.6,
                intelligencePriority: 0.8
            ),
            systemPrompt: "You are a creative marketing copywriter.",
            temperature: 0.8,  // Higher temperature for creativity
            meta: Metadata(fields: ["contentType": "marketing-copy"])
        )

        // Test parameter encoding for both scenarios
        let encoder = JSONEncoder()

        let analysisData = try encoder.encode(dataAnalysisParams)
        let creativeData = try encoder.encode(creativeParams)

        // Test decoding
        let decoder = JSONDecoder()
        let decodedAnalysis = try decoder.decode(
            CreateSamplingMessage.Parameters.self, from: analysisData)
        let decodedCreative = try decoder.decode(
            CreateSamplingMessage.Parameters.self, from: creativeData)

        #expect(decodedAnalysis == dataAnalysisParams)
        #expect(decodedCreative == creativeParams)
    }

    @Test("Cancelling the task awaiting requestSampling withdraws the request", .timeLimit(.minutes(1)))
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testCancellingRequestSamplingWithdrawsRequest() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "SamplingCancelServer", version: "1.0"))
        let client = Client(
            info: .init(name: "SamplingCancelClient", version: "1.0"),
            capabilities: .init(sampling: .init()), configuration: .handshake)
        let started = Flag()
        let handlerCancelled = Flag()
        await client.withSamplingHandler { _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                if error is CancellationError { await handlerCancelled.set() }
                throw error
            }
            return CreateSamplingMessage.Result(
                model: "test-model", role: .assistant, content: .text("late"), stopReason: .endTurn)
        }
        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let sampling = Task { try await server.requestSampling(messages: [.user("Hi")], maxTokens: 10) }
        try #require(await eventually { await started.isSet })
        sampling.cancel()

        let result = await outcome(within: .seconds(30)) { try await sampling.value }
        #expect(result.error is CancellationError, "got \(result)")
        // The client got notifications/cancelled and cancelled its handler.
        #expect(await eventually { await handlerCancelled.isSet })

        await client.disconnect()
        await server.stop()
    }

    @Test("Cancelling requestSampling sends notifications/cancelled for its request", .timeLimit(.minutes(1)))
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testCancellingRequestSamplingSendsCancelledNotification() async throws {
        let server = Server(info: .init(name: "SamplingCancelServer", version: "1.0"))
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize(capabilities: #"{"sampling":{}}"#)

        let sampling = Task { try await server.requestSampling(messages: [.user("Hi")], maxTokens: 10) }
        let request = try #require(
            await peer.first { $0.objectValue?["method"]?.stringValue == CreateSamplingMessage.name })
        sampling.cancel()

        let result = await outcome(within: .seconds(30)) { try await sampling.value }
        #expect(result.error is CancellationError, "got \(result)")
        let cancelled = try #require(
            await peer.first { $0.objectValue?["method"]?.stringValue == CancelledNotification.name })
        let params = cancelled.objectValue?["params"]?.objectValue
        #expect(params?["requestId"] == request.objectValue?["id"])
        #expect(params?["reason"] == "The server stopped waiting for the response")

        await peer.stop()
        await server.stop()
    }

    @Test("A request cancelled before it is sent is not sent", .timeLimit(.minutes(1)))
    @available(*, deprecated, message: "Tests the deprecated sampling API (SEP-2577)")
    func testCancelledRequestSamplingIsNotSent() async throws {
        let server = Server(info: .init(name: "SamplingCancelServer", version: "1.0"))
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        try await server.start(transport: serverEnd)
        let peer = RawPeer(clientEnd)
        try await peer.start()
        try await peer.initialize(capabilities: #"{"sampling":{}}"#)

        let sampling = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await server.requestSampling(messages: [.user("Hi")], maxTokens: 10)
        }
        let result = await outcome(within: .seconds(30)) { try await sampling.value }
        #expect(result.error is CancellationError, "got \(result)")

        // Every message the server sent before this ping's answer has arrived.
        try await peer.sync("after-cancel")
        let methods = await peer.received.compactMap { $0.objectValue?["method"]?.stringValue }
        #expect(!methods.contains(CreateSamplingMessage.name))
        #expect(!methods.contains(CancelledNotification.name))

        await peer.stop()
        await server.stop()
    }
}

@Suite("Sampling context inclusion cap", .timeLimit(.minutes(1)))
struct SamplingContextInclusionCapTests {
    private actor Seen {
        private(set) var values: [Sampling.ContextInclusion?] = []
        func record(_ value: Sampling.ContextInclusion?) { values.append(value) }
    }

    /// Connects a client to a server whose tool asks it for sampling with
    /// `requested`: a `sampling/createMessage` request at 2025-11-25, an input
    /// request at 2026-07-28. Returns what the handler saw, one value for each call.
    @available(*, deprecated, message: "Uses the deprecated sampling API (SEP-2577)")
    private func seenByHandler(
        configuration: Client.Configuration, requested: Sampling.ContextInclusion?
    ) async throws -> [Sampling.ContextInclusion?] {
        let handshake = configuration.protocolMode == .handshake
        let server = Server(info: .init(name: "CapTestServer", version: "1.0"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { params, context in
            if handshake {
                _ = try await context.requestSampling(
                    messages: [.user("hi")], includeContext: requested, maxTokens: 10)
            } else if params.inputResponses?["model"] == nil {
                return .inputRequired(
                    .requests([
                        "model": .sampling(.init(messages: [.user("hi")], maxTokens: 10, includeContext: requested))
                    ]))
            }
            return .init(content: [.text("done")])
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)

        let client = Client(
            info: .init(name: "CapTestClient", version: "1.0"),
            capabilities: .init(sampling: .init(context: .init())), configuration: configuration)
        let seen = Seen()
        await client.withSamplingHandler { parameters in
            await seen.record(parameters.includeContext)
            return CreateSamplingMessage.Result(
                model: "test-model", role: .assistant, content: .text("ok"), stopReason: .endTurn)
        }
        try await client.connect(transport: clientTransport)
        _ = try await client.callTool(name: "sample")
        await client.disconnect()
        await server.stop()
        return await seen.values
    }

    @Test("ContextInclusion is ordered none < thisServer < allServers")
    func ordering() {
        let none = Sampling.ContextInclusion.none
        #expect(none < thisServer)
        #expect(thisServer < allServers)
        #expect(none < allServers)
        #expect(!(allServers < thisServer))
        #expect(!(none < none))
        #expect([allServers, none, thisServer].sorted() == [none, thisServer, allServers])
    }

    @Test("The default cap is none")
    func defaultCap() {
        #expect(Client.Configuration().maximumContextInclusion == Sampling.ContextInclusion.none)
        #expect(Client.Configuration.default.maximumContextInclusion == Sampling.ContextInclusion.none)
        #expect(Client.Configuration.strict.maximumContextInclusion == Sampling.ContextInclusion.none)
    }

    @Test("The cap is saved with the configuration, and a missing key is none")
    func configurationCoding() throws {
        let configuration = Client.Configuration(maximumContextInclusion: thisServer)
        let json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        #expect(json["maximumContextInclusion"] as? String == "thisServer")
        #expect(try JSONDecoder().decode(Client.Configuration.self, from: JSONEncoder().encode(configuration)) == configuration)

        let saved = try JSONDecoder().decode(Client.Configuration.self, from: Data(#"{"strict":true}"#.utf8))
        #expect(saved.maximumContextInclusion == Sampling.ContextInclusion.none)
    }

    @Test(
        "The client lowers a requested includeContext to the cap before the handler runs",
        arguments: [Client.ProtocolMode.handshake, .automatic],
        [
            // (cap, requested, seen by the handler)
            (nil, allServers, Sampling.ContextInclusion.none),
            (nil, thisServer, Sampling.ContextInclusion.none),
            (nil, Sampling.ContextInclusion.none, Sampling.ContextInclusion.none),
            (thisServer, allServers, thisServer),
            (thisServer, thisServer, thisServer),
            (thisServer, Sampling.ContextInclusion.none, Sampling.ContextInclusion.none),
            (allServers, allServers, allServers),
            (allServers, thisServer, thisServer),
        ] as [(Sampling.ContextInclusion?, Sampling.ContextInclusion, Sampling.ContextInclusion)]
    )
    @available(*, deprecated, message: "Uses the deprecated sampling API (SEP-2577)")
    func cap(
        mode: Client.ProtocolMode,
        row: (cap: Sampling.ContextInclusion?, requested: Sampling.ContextInclusion, expected: Sampling.ContextInclusion)
    ) async throws {
        var configuration = Client.Configuration(protocolMode: mode)
        if let cap = row.cap { configuration.maximumContextInclusion = cap }
        let seen = try await seenByHandler(configuration: configuration, requested: row.requested)
        #expect(seen == [row.expected])
    }

    @Test("A request without includeContext stays without", arguments: [Client.ProtocolMode.handshake, .automatic])
    @available(*, deprecated, message: "Uses the deprecated sampling API (SEP-2577)")
    func absentStaysAbsent(mode: Client.ProtocolMode) async throws {
        let configuration = Client.Configuration(protocolMode: mode)
        let seen = try await seenByHandler(configuration: configuration, requested: nil)
        #expect(seen.count == 1)
        #expect(seen.first == .some(nil))
    }

    @Test("The cap keeps every other field of the request")
    func cappingKeepsFields() {
        let params = CreateSamplingMessage.Parameters(
            messages: [.user("hi")],
            maxTokens: 10,
            modelPreferences: .init(hints: [.init(name: "claude")], intelligencePriority: 0.9),
            systemPrompt: "system",
            includeContext: allServers,
            temperature: 0.5,
            stopSequences: ["END"],
            metadata: ["k": .string("v")],
            meta: Metadata(fields: ["vendor.example/key": .string("value")])
        )
        let capped = params.capping(includeContext: Sampling.ContextInclusion.none)
        #expect(capped.includeContext == Sampling.ContextInclusion.none)
        #expect(
            CreateSamplingMessage.Parameters(
                messages: params.messages, maxTokens: params.maxTokens,
                modelPreferences: params.modelPreferences,
                systemPrompt: params.systemPrompt, includeContext: Sampling.ContextInclusion.none,
                temperature: params.temperature,
                stopSequences: params.stopSequences, metadata: params.metadata, meta: params.meta) == capped)
        #expect(params.capping(includeContext: allServers) == params)
    }
}

@Suite("Sampling 2025-11-25 Spec Tests")
struct Sampling2025_11_25Tests {
    @Test("Audio content encoding and decoding")
    func testAudioContent() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let audioMessage: Sampling.Message = .user(
            .audio(Data("audio bytes".utf8), mimeType: "audio/mp3"))

        let data = try encoder.encode(audioMessage)
        let decoded = try decoder.decode(Sampling.Message.self, from: data)

        #expect(decoded.role == .user)
        if case .single(.audio(let audioData, let mimeType, _, _)) = decoded.content {
            #expect(audioData == Data("audio bytes".utf8))
            #expect(mimeType == "audio/mp3")
        } else {
            #expect(Bool(false), "Expected audio content")
        }
    }

    @Test("StopReason.toolUse encoding and decoding")
    func testToolUseStopReason() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let result = CreateSamplingMessage.Result(
            model: "claude-4",
            role: .assistant,
            content: .single(.text("I need to use a tool")),
            stopReason: .toolUse
        )

        let data = try encoder.encode(result)
        let decoded = try decoder.decode(CreateSamplingMessage.Result.self, from: data)

        #expect(decoded == result)
    }

    @Test("Multiple content blocks")
    func testMultipleContentBlocks() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let blocks: [Sampling.Message.Content.ContentBlock] = [
            .text("Here's an image:"),
            .image(Data("image bytes".utf8), mimeType: "image/png"),
            .text("And some audio:"),
            .audio(Data("audio bytes".utf8), mimeType: "audio/mp3")
        ]

        let content = Sampling.Message.Content.multiple(blocks)

        let message = Sampling.Message.assistant(content)
        let data = try encoder.encode(message)
        let decoded = try decoder.decode(Sampling.Message.self, from: data)

        #expect(decoded == message)
    }

    @Test("Tools parameter encoding and decoding")
    func testToolsParameter() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let tool = Tool(
            name: "get_weather",
            description: "Get current weather",
            inputSchema: [
                "type": "object",
                "properties": [
                    "location": ["type": "string"]
                ]
            ]
        )

        let params = CreateSamplingMessage.Parameters(
            messages: [.user("What's the weather?")],
            maxTokens: 100,
            tools: [tool],
            toolChoice: .init(mode: .auto)
        )

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(CreateSamplingMessage.Parameters.self, from: data)

        #expect(decoded == params)
    }

    @Test("Client sampling capabilities with sub-capabilities")
    func testSamplingSubCapabilities() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let capabilities = Client.Capabilities(
            sampling: .init(tools: .init(), context: .init())
        )

        #expect(capabilities.sampling?.tools != nil)
        #expect(capabilities.sampling?.context != nil)

        let data = try encoder.encode(capabilities)
        let decoded = try decoder.decode(Client.Capabilities.self, from: data)

        #expect(decoded == capabilities)
    }
}

@Suite("Sampling binary content")
struct SamplingBinaryContentTests {
    private let png = Data([0x89, 0x50, 0x4E, 0x47])
    private let pngBlock = #"{"data":"iVBORw==","mimeType":"image/png","type":"image"}"#

    private func message(_ json: String) throws -> Sampling.Message {
        try JSONDecoder().decode(Sampling.Message.self, from: Data(json.utf8))
    }

    @Test("Sampling image and audio blocks encode base64 data")
    func goldens() throws {
        #expect(try wireString(Sampling.Message.user(.image(png, mimeType: "image/png"))) == #"{"content":\#(pngBlock),"role":"user"}"#)
        let audio = Sampling.Message.Content.ContentBlock.audio(Data("RIFF".utf8), mimeType: "audio/wav")
        #expect(try wireString(audio) == #"{"data":"UklGRg==","mimeType":"audio/wav","type":"audio"}"#)
        let multiple = Sampling.Message.assistant(.multiple([.image(png, mimeType: "image/png"), audio]))
        #expect(
            try wireString(multiple)
                == #"{"content":[\#(pngBlock),{"data":"UklGRg==","mimeType":"audio/wav","type":"audio"}],"role":"assistant"}"#)
        let wrapped = #"{"role":"user","content":{"type":"image","data":"iVBO\nRw","mimeType":"image/png"}}"#
        #expect(try message(wrapped).content == .image(png, mimeType: "image/png"))
    }

    @Test("A tool_result block carries image bytes as base64")
    func toolResult() throws {
        let result = Sampling.ToolResultContent(
            toolUseID: "u1", content: [.image(png, mimeType: "image/png"), .audio(Data("RIFF".utf8), mimeType: "audio/wav")])
        let block = Sampling.Message.Content.ContentBlock.toolResult(result)
        let audioBlock = #"{"data":"UklGRg==","mimeType":"audio/wav","type":"audio"}"#
        #expect(
            try wireString(block)
                == #"{"content":[\#(pngBlock),\#(audioBlock)],"toolUseId":"u1","type":"tool_result"}"#)
        let decoded = try JSONDecoder().decode(Sampling.Message.Content.ContentBlock.self, from: Data(try wireString(block).utf8))
        #expect(decoded == block)

        let bad = #"{"type":"tool_result","toolUseId":"u1","content":[{"type":"audio","data":"%%%","mimeType":"audio/wav"}]}"#
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(Sampling.Message.Content.ContentBlock.self, from: Data(bad.utf8))
        }
        #expect(codingPath(of: error) == ["content", "0", "data"])
    }

    @Test("A bad image in a multi-block message reports the base64 error")
    func badImageInArray() throws {
        let json = #"{"role":"user","content":[{"type":"text","text":"a"},{"type":"image","data":"%%%","mimeType":"image/png"}]}"#
        let error = try #require(throws: DecodingError.self) { try message(json) }
        guard case .dataCorrupted = error else {
            Issue.record("Expected dataCorrupted, got \(error)")
            return
        }
        #expect(codingPath(of: error) == ["content", "1", "data"])
    }

    @Test("A content array with an invalid block reports that block's error")
    func invalidBlockInArray() throws {
        let json = #"{"role":"user","content":[{"type":"text","text":"a"},{"type":"tool_result"}]}"#
        let error = try #require(throws: DecodingError.self) { try message(json) }
        if case .typeMismatch = error { Issue.record("The array's error was replaced: \(error)") }
        #expect(codingPath(of: error).prefix(2) == ["content", "1"])
    }

    @Test("A content array of one block reads as a single block")
    func singleElementArray() throws {
        #expect(try message(#"{"role":"user","content":[{"type":"text","text":"a"}]}"#).content == .single(.text("a")))
        #expect(try message(#"{"role":"user","content":{"type":"text","text":"a"}}"#).content == .single(.text("a")))
        #expect(try message(#"{"role":"user","content":[]}"#).content == .multiple([]))
    }

    @Test("The image(_:mimeType:) and audio(_:mimeType:) helpers make single blocks")
    func helpers() {
        #expect(Sampling.Message.Content.image(png, mimeType: "image/png") == .single(.image(png, mimeType: "image/png")))
        #expect(Sampling.Message.Content.audio(png, mimeType: "audio/wav") == .single(.audio(png, mimeType: "audio/wav")))
    }

    @Test("Sampling content blocks preserve annotations, nested _meta, and expose textValue")
    func contentBlockAnnotationsAndMeta() throws {
        let annotations = Annotations(audience: [.assistant], priority: 0.8)
        let nestedMeta: Metadata = [
            "vendor.example/trace": .object(["step": .int(1), "labels": .array([.string("a")])])
        ]

        let textContent = Sampling.Message.Content.text("hello", annotations: annotations, meta: nestedMeta)
        let imageContent = Sampling.Message.Content.image(
            png, mimeType: "image/png", annotations: annotations, meta: nestedMeta)
        let audioContent = Sampling.Message.Content.audio(
            png, mimeType: "audio/wav", annotations: annotations, meta: nestedMeta)

        #expect(textContent.blocks.first?.textValue == "hello")
        #expect(imageContent.blocks.first?.textValue == nil)
        #expect(audioContent.blocks.first?.textValue == nil)

        for content in [textContent, imageContent, audioContent] {
            let block = try #require(content.blocks.first)
            let data = try JSONEncoder().encode(block)
            let wire = try JSONDecoder().decode(Value.self, from: data)
            expectWire(
                wire,
                matches: [
                    "annotations": ["audience": ["assistant"], "priority": 0.8],
                    "_meta": ["vendor.example/trace": ["step": 1, "labels": ["a"]]],
                ])
            let decoded = try JSONDecoder().decode(Sampling.Message.Content.ContentBlock.self, from: data)
            #expect(decoded == block)
        }

        // Absent annotations and _meta are omitted from the wire JSON across all three block kinds.
        let bareBlocks: [Sampling.Message.Content.ContentBlock] = [
            .text("plain"),
            .image(png, mimeType: "image/png"),
            .audio(png, mimeType: "audio/wav"),
        ]
        for bare in bareBlocks {
            let bareData = try JSONEncoder().encode(bare)
            let bareWire = try JSONDecoder().decode(Value.self, from: bareData)
            expectWireLacks(bareWire, "annotations")
            expectWireLacks(bareWire, "_meta")
        }
    }

    @Test("Sampling.Message dynamic role init and CreateSamplingMessage.Parameters Request.meta merging")
    func testSamplingDynamicRoleAndMetaMerging() throws {
        let role: Role = .user
        let message = Sampling.Message(role: role, content: .text("hi"), meta: Metadata(fields: ["m": "1"]))
        #expect(message == .user(.text("hi"), meta: Metadata(fields: ["m": "1"])))

        let params = CreateSamplingMessage.Parameters(
            messages: [message],
            maxTokens: 32,
            meta: Metadata(fields: ["k": "own"]))
        let request = CreateSamplingMessage.request(
            params, id: 1, meta: Metadata(fields: ["k": "outer", "outerOnly": "yes"]))
        let json = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(request))
        let meta = json.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(meta?["k"] == .string("own"))
        #expect(meta?["outerOnly"] == .string("yes"))
    }
}
