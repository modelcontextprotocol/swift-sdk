import Foundation
import Testing

@testable import MCP

@Suite("Prompt Tests")
struct PromptTests {
    @Test("Prompt initialization with valid parameters")
    func testPromptInitialization() throws {
        let argument = Prompt.Argument(
            name: "test_arg",
            title: "Test Argument Title",
            description: "A test argument",
            isRequired: true
        )

        let prompt = Prompt(
            name: "test_prompt",
            title: "Test Prompt Title",
            description: "A test prompt",
            arguments: [argument]
        )

        #expect(prompt.name == "test_prompt")
        #expect(prompt.title == "Test Prompt Title")
        #expect(prompt.description == "A test prompt")
        #expect(prompt.arguments?.count == 1)
        #expect(prompt.arguments?[0].name == "test_arg")
        #expect(prompt.arguments?[0].title == "Test Argument Title")
        #expect(prompt.arguments?[0].description == "A test argument")
        #expect(prompt.arguments?[0].isRequired == true)
    }

    @Test("Prompt Message encoding and decoding")
    func testPromptMessageEncodingDecoding() throws {
        let textMessage: Prompt.Message = .user("Hello, world!")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(textMessage)
        let decoded = try decoder.decode(Prompt.Message.self, from: data)

        #expect(decoded.role == .user)
        if case .text(let text, _, _) = decoded.content {
            #expect(text == "Hello, world!")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("Prompt Message Content types encoding and decoding")
    func testPromptMessageContentTypes() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // Test text content
        let textContent = Prompt.Message.Content.text("Test text")
        let textData = try encoder.encode(textContent)
        let decodedText = try decoder.decode(Prompt.Message.Content.self, from: textData)
        if case .text(let text, _, _) = decodedText {
            #expect(text == "Test text")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test audio content
        let audioContent = Prompt.Message.Content.audio(
            Data("audio bytes".utf8), mimeType: "audio/wav")
        let audioData = try encoder.encode(audioContent)
        let decodedAudio = try decoder.decode(Prompt.Message.Content.self, from: audioData)
        if case .audio(let data, let mimeType, _, _) = decodedAudio {
            #expect(data == Data("audio bytes".utf8))
            #expect(mimeType == "audio/wav")
        } else {
            #expect(Bool(false), "Expected audio content")
        }

        // Test image content
        let imageContent = Prompt.Message.Content.image(Data("image bytes".utf8), mimeType: "image/png")
        let imageData = try encoder.encode(imageContent)
        let decodedImage = try decoder.decode(Prompt.Message.Content.self, from: imageData)
        if case .image(let data, let mimeType, _, _) = decodedImage {
            #expect(data == Data("image bytes".utf8))
            #expect(mimeType == "image/png")
        } else {
            #expect(Bool(false), "Expected image content")
        }

        // Test resource content
        let textResourceContent = Resource.Content.text(
            "Sample text",
            uri: "file://test.txt",
            mimeType: "text/plain"
        )
        let resourceContent = Prompt.Message.Content.resource(textResourceContent, annotations: nil, meta: nil)
        let resourceData = try encoder.encode(resourceContent)
        let decodedResource = try decoder.decode(Prompt.Message.Content.self, from: resourceData)
        if case .resource(let resourceData, let annotations, let meta) = decodedResource {
            #expect(resourceData.uri == "file://test.txt")
            #expect(resourceData.mimeType == "text/plain")
            #expect(resourceData.body == .text("Sample text"))
            #expect(annotations == nil)
            #expect(meta == nil)
        } else {
            #expect(Bool(false), "Expected resource content")
        }
    }

    @Test("Prompt content blocks round-trip annotations and meta on text, image, audio, and resourceLink")
    func testPromptContentAnnotationsAndMetaRoundTrip() throws {
        let annotations = Annotations(
            audience: [.user, .assistant],
            priority: 0.75,
            lastModified: "2026-01-05T10:00:00Z"
        )
        let meta = Metadata(fields: ["vendor.example/source": .string("prompt")])

        let blocks: [Prompt.Message.Content] = [
            .text("Annotated prompt text", annotations: annotations, meta: meta),
            .image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png", annotations: annotations, meta: meta),
            .audio(Data("RIFF".utf8), mimeType: "audio/wav", annotations: annotations, meta: meta),
            .resourceLink(
                Resource(
                    name: "guide",
                    uri: "file:///guide.md",
                    title: "Guide",
                    description: "Usage guide",
                    mimeType: "text/markdown",
                    size: 128,
                    annotations: annotations,
                    icons: [Icon(src: "https://example.com/guide.png", mimeType: "image/png")],
                    meta: meta
                )
            ),
        ]

        for block in blocks {
            let wire = try wireString(block)
            let wireObject = try JSONDecoder().decode(Value.self, from: Data(wire.utf8)).objectValue
            #expect(wireObject?["annotations"] != nil)
            #expect(wireObject?["_meta"] == ["vendor.example/source": "prompt"])

            let decoded = try JSONDecoder().decode(Prompt.Message.Content.self, from: Data(wire.utf8))
            #expect(decoded == block)
        }
    }

    @Test("Prompt Reference validation")
    func testPromptReference() throws {
        let reference = Prompt.Reference(name: "test_prompt", title: "Test Prompt Title")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(reference)
        let decoded = try decoder.decode(Prompt.Reference.self, from: data)

        #expect(decoded == reference)
    }

    @Test("GetPrompt parameters validation")
    func testGetPromptParameters() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let arguments: [String: String] = [
            "param1": "value1",
            "param2": "42",
        ]

        let params = GetPrompt.Parameters(name: "test_prompt", arguments: arguments)
        let data = try encoder.encode(params)
        let decoded = try decoder.decode(GetPrompt.Parameters.self, from: data)

        #expect(decoded == params)
    }

    @Test("GetPrompt result validation")
    func testGetPromptResult() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let messages: [Prompt.Message] = [
            .user("User message"),
            .assistant("Assistant response"),
        ]

        let result = GetPrompt.Result(messages: messages, description: "Test description")
        let data = try encoder.encode(result)
        let decoded = try decoder.decode(GetPrompt.Result.self, from: data)

        #expect(decoded == result)
    }

    @Test("ListPrompts parameters validation")
    func testListPromptsParameters() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let params = ListPrompts.Parameters(cursor: "next_page")
        let data = try encoder.encode(params)
        let decoded = try decoder.decode(ListPrompts.Parameters.self, from: data)

        #expect(decoded == params)

        let emptyParams = ListPrompts.Parameters()
        let emptyData = try encoder.encode(emptyParams)
        let decodedEmpty = try decoder.decode(ListPrompts.Parameters.self, from: emptyData)

        #expect(decodedEmpty == emptyParams)
        #expect(ListPrompts.Parameters(cursor: nil) == emptyParams)
    }

    @Test("Prompt.Reference rejects mismatched type on decode")
    func testPromptReferenceRejectsWrongType() throws {
        let badJSON = Data(#"{"type":"ref/resource","name":"prompt-a"}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Prompt.Reference.self, from: badJSON)
        }
    }

    @Test("Prompt.Message dynamic role initializer")
    func testPromptMessageDynamicRoleInit() {
        let role: Role = .assistant
        let message = Prompt.Message(role: role, content: .text("hello"))
        #expect(message == .assistant(.text("hello")))
    }

    @Test("ListPrompts request decoding with omitted params")
    func testListPromptsRequestDecodingWithOmittedParams() throws {
        // Test decoding when params field is omitted
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","method":"prompts/list"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<ListPrompts>.self, from: data)

        #expect(decoded.id == "test-id")
        #expect(decoded.method == ListPrompts.name)
    }

    @Test("ListPrompts request decoding with null params")
    func testListPromptsRequestDecodingWithNullParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","method":"prompts/list","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<ListPrompts>.self, from: data)

        #expect(decoded.id == "test-id")
        #expect(decoded.method == ListPrompts.name)
    }

    @Test("ListPrompts result validation")
    func testListPromptsResult() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let prompts = [
            Prompt(name: "prompt1", description: "First prompt"),
            Prompt(name: "prompt2", description: "Second prompt"),
        ]

        let result = ListPrompts.Result(prompts: prompts, nextCursor: "next_page")
        let data = try encoder.encode(result)
        let decoded = try decoder.decode(ListPrompts.Result.self, from: data)

        #expect(decoded == result)
    }

    @Test("PromptListChanged notification name validation")
    func testPromptListChangedNotification() throws {
        #expect(PromptListChangedNotification.name == "notifications/prompts/list_changed")
    }

    @Test("Prompt Message factory methods")
    func testPromptMessageFactoryMethods() throws {
        // Test user message factory method
        let userMessage: Prompt.Message = .user("Hello, world!")
        #expect(userMessage.role == .user)
        if case .text(let text, _, _) = userMessage.content {
            #expect(text == "Hello, world!")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test assistant message factory method
        let assistantMessage: Prompt.Message = .assistant("Hi there!")
        #expect(assistantMessage.role == .assistant)
        if case .text(let text, _, _) = assistantMessage.content {
            #expect(text == "Hi there!")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test with image content
        let imageMessage: Prompt.Message = .user(.image(Data("image bytes".utf8), mimeType: "image/png"))
        #expect(imageMessage.role == .user)
        if case .image(let data, let mimeType, _, _) = imageMessage.content {
            #expect(data == Data("image bytes".utf8))
            #expect(mimeType == "image/png")
        } else {
            #expect(Bool(false), "Expected image content")
        }

        // Test with audio content
        let audioMessage: Prompt.Message = .assistant(
            .audio(Data("audio bytes".utf8), mimeType: "audio/wav"))
        #expect(audioMessage.role == .assistant)
        if case .audio(let data, let mimeType, _, _) = audioMessage.content {
            #expect(data == Data("audio bytes".utf8))
            #expect(mimeType == "audio/wav")
        } else {
            #expect(Bool(false), "Expected audio content")
        }

        // Test with resource content
        let resourceContent = Resource.Content.text(
            "Sample text",
            uri: "file://test.txt",
            mimeType: "text/plain"
        )
        let resourceMessage: Prompt.Message = .user(.resource(resourceContent, annotations: nil, meta: nil))
        #expect(resourceMessage.role == .user)
        if case .resource(let resource, let annotations, let meta) = resourceMessage.content {
            #expect(resource.uri == "file://test.txt")
            #expect(resource.mimeType == "text/plain")
            #expect(resource.body == .text("Sample text"))
            #expect(annotations == nil)
            #expect(meta == nil)
        } else {
            #expect(Bool(false), "Expected resource content")
        }
    }

    @Test("Prompt Content ExpressibleByStringLiteral")
    func testPromptContentExpressibleByStringLiteral() throws {
        // Test string literal assignment
        let content: Prompt.Message.Content = "Hello from string literal"

        if case .text(let text, _, _) = content {
            #expect(text == "Hello from string literal")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in message creation
        let message: Prompt.Message = .user("Direct string literal")
        if case .text(let text, _, _) = message.content {
            #expect(text == "Direct string literal")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in array context
        let messages: [Prompt.Message] = [
            .user("First message"),
            .assistant("Second message"),
            .user("Third message"),
        ]

        #expect(messages.count == 3)
        #expect(messages[0].role == .user)
        #expect(messages[1].role == .assistant)
        #expect(messages[2].role == .user)
    }

    @Test("Prompt Content ExpressibleByStringInterpolation")
    func testPromptContentExpressibleByStringInterpolation() throws {
        let userName = "Alice"
        let position = "Software Engineer"
        let company = "TechCorp"

        // Test string interpolation
        let content: Prompt.Message.Content =
            "Hello \(userName), welcome to your \(position) interview at \(company)"

        if case .text(let text, _, _) = content {
            #expect(text == "Hello Alice, welcome to your Software Engineer interview at TechCorp")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in message creation with interpolation
        let message: Prompt.Message = .user(
            "Hi \(userName), I'm excited about the \(position) role at \(company)")
        if case .text(let text, _, _) = message.content {
            #expect(text == "Hi Alice, I'm excited about the Software Engineer role at TechCorp")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test complex interpolation
        let skills = ["Swift", "Python", "JavaScript"]
        let experience = 5
        let interviewMessage: Prompt.Message = .assistant(
            "I see you have \(experience) years of experience with \(skills.joined(separator: ", ")). That's impressive!"
        )

        if case .text(let text, _, _) = interviewMessage.content {
            #expect(
                text
                    == "I see you have 5 years of experience with Swift, Python, JavaScript. That's impressive!"
            )
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("Prompt Message factory methods with string interpolation")
    func testPromptMessageFactoryMethodsWithStringInterpolation() throws {
        let candidateName = "Bob"
        let position = "Data Scientist"
        let company = "DataCorp"
        let experience = 3

        // Test user message with interpolation
        let userMessage: Prompt.Message = .user(
            "Hello, I'm \(candidateName) and I'm interviewing for the \(position) position")
        #expect(userMessage.role == .user)
        if case .text(let text, _, _) = userMessage.content {
            #expect(text == "Hello, I'm Bob and I'm interviewing for the Data Scientist position")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test assistant message with interpolation
        let assistantMessage: Prompt.Message = .assistant(
            "Welcome \(candidateName)! Tell me about your \(experience) years of experience in data science"
        )
        #expect(assistantMessage.role == .assistant)
        if case .text(let text, _, _) = assistantMessage.content {
            #expect(text == "Welcome Bob! Tell me about your 3 years of experience in data science")
        } else {
            #expect(Bool(false), "Expected text content")
        }

        // Test in conversation array
        let conversation: [Prompt.Message] = [
            .user("Hi, I'm \(candidateName) applying for \(position) at \(company)"),
            .assistant("Welcome \(candidateName)! How many years of experience do you have?"),
            .user("I have \(experience) years of experience in the field"),
            .assistant(
                "Great! \(experience) years is solid experience for a \(position) role at \(company)"
            ),
        ]

        #expect(conversation.count == 4)

        // Verify interpolated content
        if case .text(let text, _, _) = conversation[2].content {
            #expect(text == "I have 3 years of experience in the field")
        } else {
            #expect(Bool(false), "Expected text content")
        }
    }

    @Test("Prompt ergonomic API usage patterns")
    func testPromptErgonomicAPIUsagePatterns() throws {
        // Test various ergonomic usage patterns enabled by the new API

        // Pattern 1: Simple interview conversation
        let interviewConversation: [Prompt.Message] = [
            .user("Tell me about yourself"),
            .assistant("I'm a software engineer with 5 years of experience"),
            .user("What's your biggest strength?"),
            .assistant("I'm great at problem-solving and team collaboration"),
        ]
        #expect(interviewConversation.count == 4)

        // Pattern 2: Dynamic content with interpolation
        let candidateName = "Sarah"
        let role = "Product Manager"
        let yearsExp = 7

        let dynamicConversation: [Prompt.Message] = [
            .user("Welcome \(candidateName) to the \(role) interview"),
            .assistant("Thank you! I'm excited about this \(role) opportunity"),
            .user("I see you have \(yearsExp) years of experience. Tell me about your background"),
            .assistant(
                "In my \(yearsExp) years as a \(role), I've led multiple successful product launches"
            ),
        ]
        #expect(dynamicConversation.count == 4)

        // Pattern 3: Mixed content types
        let mixedContent: [Prompt.Message] = [
            .user("Please review this design mockup"),
            .assistant(.image(Data("design_mockup_data".utf8), mimeType: "image/png")),
            .user("What do you think of the user flow?"),
            .assistant(
                "The design looks clean and intuitive. I particularly like the navigation structure."
            ),
        ]
        #expect(mixedContent.count == 4)

        // Verify content types
        if case .text = mixedContent[0].content,
            case .image = mixedContent[1].content,
            case .text = mixedContent[2].content,
            case .text = mixedContent[3].content
        {
            // All content types are correct
        } else {
            #expect(Bool(false), "Content types don't match expected pattern")
        }

        // Pattern 4: Encoding/decoding still works
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(interviewConversation)
        let decoded = try decoder.decode([Prompt.Message].self, from: data)

        #expect(decoded.count == 4)
        #expect(decoded[0].role == .user)
        #expect(decoded[1].role == .assistant)
        #expect(decoded[2].role == .user)
        #expect(decoded[3].role == .assistant)
    }

    @Test("arguments null reads as absent: the Go SDK sends it for a call without arguments")
    func testNullArgumentsAreAbsent() throws {
        let decoder = JSONDecoder()
        let prompt = try decoder.decode(GetPrompt.Parameters.self, from: Data(#"{"name":"p","arguments":null}"#.utf8))
        #expect(prompt.arguments == nil)
        let call = try decoder.decode(CallTool.Parameters.self, from: Data(#"{"name":"t","arguments":null}"#.utf8))
        #expect(call.arguments == nil)
    }

    @Test("Prompt image and audio content encode their bytes as base64 data")
    func imageAndAudioGoldens() throws {
        let image = Prompt.Message.Content.image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        #expect(try wireString(image) == #"{"data":"iVBORw==","mimeType":"image/png","type":"image"}"#)
        let audio = Prompt.Message.Content.audio(Data("RIFF".utf8), mimeType: "audio/wav")
        #expect(try wireString(audio) == #"{"data":"UklGRg==","mimeType":"audio/wav","type":"audio"}"#)
        let message = Prompt.Message.user(image)
        #expect(
            try wireString(message)
                == #"{"content":{"data":"iVBORw==","mimeType":"image/png","type":"image"},"role":"user"}"#)
    }

    @Test("Prompt image and audio decode a fixed base64 literal")
    func imageAndAudioDecodeLiteral() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        for data in [#""iVBORw==""#, #""iVBO\nRw""#] {
            let image = #"{"type":"image","data":\#(data),"mimeType":"image/png"}"#
            #expect(
                try JSONDecoder().decode(Prompt.Message.Content.self, from: Data(image.utf8))
                    == .image(png, mimeType: "image/png"))
            let audio = #"{"type":"audio","data":\#(data),"mimeType":"audio/wav"}"#
            #expect(
                try JSONDecoder().decode(Prompt.Message.Content.self, from: Data(audio.utf8))
                    == .audio(png, mimeType: "audio/wav"))
        }
    }

    @Test("Prompt image and audio data that is not base64 fails", arguments: ["image", "audio"])
    func imageAndAudioInvalidData(type: String) throws {
        let json = #"{"type":"\#(type)","data":"not base64!","mimeType":"x/y"}"#
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(Prompt.Message.Content.self, from: Data(json.utf8))
        }
        guard case .dataCorrupted = error else {
            Issue.record("Expected dataCorrupted, got \(error)")
            return
        }
        #expect(codingPath(of: error) == ["data"])
    }

    @Test("A GetPrompt result with one bad image fails")
    func getPromptWithBadImage() throws {
        let json = #"""
            {"messages":[{"role":"user","content":{"type":"text","text":"a"}},
            {"role":"user","content":{"type":"image","data":"%%%","mimeType":"image/png"}}]}
            """#
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(GetPrompt.Result.self, from: Data(json.utf8))
        }
        #expect(codingPath(of: error) == ["messages", "1", "content", "data"])
    }
}

@Suite("Prompt Integration Tests")
struct PromptIntegrationTests {

    @Test("List prompts with empty results")
    func testListPromptsEmpty() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init())
        )

        // Register list prompts handler
        await server.setHandler(for: ListPrompts.self) { _, _ in
            ListPrompts.Result(prompts: [])
        }

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let result = try await client.listPrompts()
        let (prompts, nextCursor) = (result.prompts, result.nextCursor)

        #expect(prompts.isEmpty)
        #expect(nextCursor == nil)

        await server.stop()
        await client.disconnect()
    }

    @Test("List prompts with multiple results")
    func testListPromptsWithResults() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init())
        )

        let expectedPrompts = [
            Prompt(
                name: "greeting",
                title: "Greeting Prompt",
                description: "A friendly greeting prompt"
            ),
            Prompt(
                name: "interview",
                title: "Interview Prompt",
                description: "An interview preparation prompt",
                arguments: [
                    Prompt.Argument(
                        name: "position",
                        title: "Job Position",
                        description: "The job position to interview for",
                        isRequired: true
                    )
                ]
            ),
        ]

        // Register list prompts handler
        await server.setHandler(for: ListPrompts.self) { _, _ in
            ListPrompts.Result(prompts: expectedPrompts, nextCursor: "page2")
        }

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let result = try await client.listPrompts()
        let (prompts, nextCursor) = (result.prompts, result.nextCursor)

        #expect(prompts == expectedPrompts)
        #expect(nextCursor == "page2")

        await server.stop()
        await client.disconnect()
    }

    @Test("Get prompt with messages")
    func testGetPrompt() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init())
        )

        let expectedMessages: [Prompt.Message] = [
            .user("Hello, I'd like to schedule an interview for the Software Engineer position"),
            .assistant("I'd be happy to help you prepare for the Software Engineer interview. Let's discuss your background."),
        ]

        // Register get prompt handler
        await server.setHandler(for: GetPrompt.self) { params, _ in
            #expect(params.name == "interview")
            #expect(params.arguments?["position"] == "Software Engineer")

            return GetPrompt.Result(
                messages: expectedMessages,
                description: "Interview preparation prompt"
            )
        }

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let result = try await client.getPrompt(
            name: "interview",
            arguments: ["position": "Software Engineer"]
        )
        let (description, messages) = (result.description, result.messages)

        #expect(description == "Interview preparation prompt")
        #expect(messages == expectedMessages)

        await server.stop()
        await client.disconnect()
    }

    @Test("Get prompt with mixed content types")
    func testGetPromptMixedContent() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init())
        )

        let expectedMessages: [Prompt.Message] = [
            .user("Please review this design mockup:"),
            .user(.image(Data("image bytes".utf8), mimeType: "image/png")),
            .assistant("I'll analyze the design mockup for you."),
            .assistant(.audio(Data("audio bytes".utf8), mimeType: "audio/mp3")),
        ]

        // Register get prompt handler
        await server.setHandler(for: GetPrompt.self) { params, _ in
            #expect(params.name == "design_review")

            return GetPrompt.Result(
                messages: expectedMessages,
                description: "Design review prompt with multimedia"
            )
        }

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let result = try await client.getPrompt(name: "design_review")
        let (description, messages) = (result.description, result.messages)

        #expect(description == "Design review prompt with multimedia")
        #expect(messages == expectedMessages)

        await server.stop()
        await client.disconnect()
    }

    @Test("Prompt with resource content")
    func testPromptWithResourceContent() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init())
        )

        let resourceContent = Resource.Content.text(
            "Code review content",
            uri: "file://code.swift",
            mimeType: "text/plain"
        )

        let expectedMessages: [Prompt.Message] = [
            .user("Review this code:"),
            .user(.resource(resourceContent, annotations: nil, meta: nil)),
            .assistant("I'll review the code for you."),
        ]

        // Register get prompt handler
        await server.setHandler(for: GetPrompt.self) { _, _ in
            GetPrompt.Result(
                messages: expectedMessages,
                description: "Code review prompt"
            )
        }

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let result = try await client.getPrompt(name: "code_review")
        let (description, messages) = (result.description, result.messages)

        #expect(description == "Code review prompt")
        #expect(messages == expectedMessages)

        await server.stop()
        await client.disconnect()
    }

    @Test("List prompts with pagination")
    func testListPromptsWithPagination() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init())
        )

        // Register list prompts handler with pagination
        await server.setHandler(for: ListPrompts.self) { params, _ in
            if let cursor = params.cursor {
                #expect(cursor == "page2")
                return ListPrompts.Result(
                    prompts: [
                        Prompt(name: "prompt3", description: "Third prompt"),
                        Prompt(name: "prompt4", description: "Fourth prompt"),
                    ],
                    nextCursor: nil
                )
            } else {
                return ListPrompts.Result(
                    prompts: [
                        Prompt(name: "prompt1", description: "First prompt"),
                        Prompt(name: "prompt2", description: "Second prompt"),
                    ],
                    nextCursor: "page2"
                )
            }
        }

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // First page
        let page1 = try await client.listPrompts()
        let (page1Prompts, page1Cursor) = (page1.prompts, page1.nextCursor)
        #expect(page1Prompts.count == 2)
        #expect(page1Prompts[0].name == "prompt1")
        #expect(page1Prompts[1].name == "prompt2")
        #expect(page1Cursor == "page2")

        // Second page
        let page2 = try await client.listPrompts(cursor: "page2")
        let (page2Prompts, page2Cursor) = (page2.prompts, page2.nextCursor)
        #expect(page2Prompts.count == 2)
        #expect(page2Prompts[0].name == "prompt3")
        #expect(page2Prompts[1].name == "prompt4")
        #expect(page2Cursor == nil)

        await server.stop()
        await client.disconnect()
    }

    @Test("Prompt without capability fails")
    func testPromptWithoutCapabilityFails() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        // Server WITHOUT prompts capability
        let server = Server(
            info: .init(name: "PromptTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "PromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should throw an error because server doesn't have prompts capability
        await #expect(throws: MCPError.self) {
            _ = try await client.listPrompts()
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode succeeds when server declares prompts capability")
    func testPromptStrictCapabilitiesSuccess() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "StrictPromptTestServer", version: "1.0"),
            capabilities: .init(prompts: .init()),
            configuration: .strict
        )

        // Register list prompts handler
        await server.setHandler(for: ListPrompts.self) { _, _ in
            ListPrompts.Result(
                prompts: [
                    Prompt(name: "test", description: "Test prompt")
                ]
            )
        }

        let client = Client(
            info: .init(name: "StrictPromptTestClient", version: "1.0"),
            configuration: .strictHandshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should succeed because server declares prompts capability
        let prompts = try await client.listPrompts().prompts

        #expect(prompts.count == 1)
        #expect(prompts[0].name == "test")

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode fails when server doesn't declare prompts capability")
    func testPromptStrictCapabilitiesError() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        // Server WITHOUT prompts capability in strict mode
        let server = Server(
            info: .init(name: "StrictPromptTestServer", version: "1.0"),
            capabilities: .init(),
            configuration: .strict
        )

        let client = Client(
            info: .init(name: "StrictPromptTestClient", version: "1.0"),
            configuration: .strictHandshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should fail because server doesn't declare prompts capability in strict mode
        await #expect(throws: MCPError.self) {
            _ = try await client.listPrompts()
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Non-strict mode succeeds even without server capability declaration")
    func testPromptNonStrictCapabilities() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        // Server WITHOUT prompts capability in non-strict mode
        let server = Server(
            info: .init(name: "NonStrictPromptTestServer", version: "1.0"),
            capabilities: .init(),
            configuration: .default
        )

        // Register list prompts handler anyway
        await server.setHandler(for: ListPrompts.self) { _, _ in
            ListPrompts.Result(
                prompts: [
                    Prompt(name: "non_strict_test", description: "Non-strict test prompt")
                ]
            )
        }

        let client = Client(
            info: .init(name: "NonStrictPromptTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should succeed because client is in non-strict mode
        let prompts = try await client.listPrompts().prompts

        #expect(prompts.count == 1)
        #expect(prompts[0].name == "non_strict_test")

        await server.stop()
        await client.disconnect()
    }

    @Test("Prompt.Argument isRequired encodes as required on the wire and round-trips")
    func testPromptArgumentIsRequiredWireKey() throws {
        let argument = Prompt.Argument(name: "a", isRequired: true)
        let wire = try wireString(argument)
        #expect(wire == #"{"name":"a","required":true}"#)
        #expect(!wire.contains("isRequired"))
        let decoded = try JSONDecoder().decode(Prompt.Argument.self, from: Data(wire.utf8))
        #expect(decoded == argument)
    }

    @Test("Prompt.Argument isRequired omits false on the wire, defaults missing/null to false, and rejects non-booleans")
    func testPromptArgumentIsRequiredFlagCodec() throws {
        let decoder = JSONDecoder()

        #expect(try wireString(Prompt.Argument(name: "a")) == #"{"name":"a"}"#)
        #expect(try wireString(Prompt.Argument(name: "a", isRequired: false)) == #"{"name":"a"}"#)
        #expect(try wireString(Prompt.Argument(name: "a", isRequired: true)) == #"{"name":"a","required":true}"#)

        for json in [
            #"{"name":"a"}"#,
            #"{"name":"a","required":false}"#,
            #"{"name":"a","required":null}"#,
        ] {
            let decoded = try decoder.decode(Prompt.Argument.self, from: Data(json.utf8))
            #expect(decoded.isRequired == false)
        }

        let required = try decoder.decode(Prompt.Argument.self, from: Data(#"{"name":"a","required":true}"#.utf8))
        #expect(required.isRequired == true)

        for bad in [
            #"{"name":"a","required":"yes"}"#,
            #"{"name":"a","required":1}"#,
        ] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(Prompt.Argument.self, from: Data(bad.utf8))
            }
        }
    }
}
