import Testing

import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

@testable import MCP

@Suite("Notification Tests")
struct NotificationTests {
    struct TestNotification: Notification {
        struct Parameters: Codable, Hashable, Sendable {
            let event: String
        }
        static let name = "test.notification"
    }

    struct InitializedNotification: Notification {
        static let name = "notifications/initialized"
    }

    @Test("Notification initialization with parameters")
    func testNotificationWithParameters() throws {
        let params = TestNotification.Parameters(event: "test-event")
        let notification = TestNotification.message(params)

        #expect(notification.method == TestNotification.name)
        #expect(notification.params.event == "test-event")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(notification)
        let decoded = try decoder.decode(Message<TestNotification>.self, from: data)

        #expect(decoded.method == notification.method)
        #expect(decoded.params.event == notification.params.event)
    }

    @Test("Empty parameters notification")
    func testEmptyParametersNotification() throws {
        enum EmptyNotification: Notification {
            static let name = "empty.notification"
        }

        let notification = EmptyNotification.message()

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(notification)
        let decoded = try decoder.decode(Message<EmptyNotification>.self, from: data)

        #expect(decoded.method == notification.method)
    }

    @Test("Initialized notification encoding")
    func testInitializedNotificationEncoding() throws {
        let notification = InitializedNotification.message()

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(notification)

        // Verify the exact JSON structure
        let json = try JSONDecoder().decode([String: Value].self, from: data)
        #expect(json["jsonrpc"] == "2.0")
        #expect(json["method"] == "notifications/initialized")
        #expect(json.count == 2, "Should only contain jsonrpc and method fields")

        // Verify we can decode it back
        let decoded = try decoder.decode(Message<InitializedNotification>.self, from: data)
        #expect(decoded.method == InitializedNotification.name)
    }

    @Test("Initialized notification decoding")
    func testInitializedNotificationDecoding() throws {
        // Create a minimal JSON string
        let jsonString = """
            {"jsonrpc":"2.0","method":"notifications/initialized"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Message<InitializedNotification>.self, from: data)

        #expect(decoded.method == InitializedNotification.name)
    }

    @Test("Resource updated notification with parameters")
    func testResourceUpdatedNotification() throws {
        let params = ResourceUpdatedNotification.Parameters(uri: "test://resource")
        let notification = ResourceUpdatedNotification.message(params)

        #expect(notification.method == ResourceUpdatedNotification.name)
        #expect(notification.params.uri == "test://resource")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(notification)

        // Verify the exact JSON structure
        let json = try JSONDecoder().decode([String: Value].self, from: data)
        #expect(json["jsonrpc"] == "2.0")
        #expect(json["method"] == "notifications/resources/updated")
        #expect(json["params"] != nil)
        #expect(json.count == 3, "Should contain jsonrpc, method, and params fields")

        // Verify we can decode it back
        let decoded = try decoder.decode(Message<ResourceUpdatedNotification>.self, from: data)
        #expect(decoded.method == ResourceUpdatedNotification.name)
        #expect(decoded.params.uri == "test://resource")
    }

    @Test("AnyNotification decoding - without params")
    func testAnyNotificationDecodingWithoutParams() throws {
        // Test decoding when params field is missing
        let jsonString = """
            {"jsonrpc":"2.0","method":"notifications/initialized"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AnyMessage.self, from: data)

        #expect(decoded.method == InitializedNotification.name)
    }

    @Test("AnyNotification decoding - with null params")
    func testAnyNotificationDecodingWithNullParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","method":"notifications/initialized","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AnyMessage.self, from: data)

        #expect(decoded.method == InitializedNotification.name)
    }

    @Test("AnyNotification decoding - with empty params")
    func testAnyNotificationDecodingWithEmptyParams() throws {
        // Test decoding when params field is empty
        let jsonString = """
            {"jsonrpc":"2.0","method":"notifications/initialized","params":{}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AnyMessage.self, from: data)

        #expect(decoded.method == InitializedNotification.name)
    }

    @Test("AnyNotification decoding - with non-empty params")
    func testAnyNotificationDecodingWithNonEmptyParams() throws {
        // Test decoding when params field has values
        let jsonString = """
            {"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"test://resource"}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AnyMessage.self, from: data)

        #expect(decoded.method == ResourceUpdatedNotification.name)
        #expect(decoded.params.objectValue?["uri"]?.stringValue == "test://resource")
    }

    @Test("Caseless-enum and struct notifications round-trip and reach client handlers")
    func testEnumAndStructNotifications() async throws {
        enum EnumNote: Notification {
            static let name = "notifications/test/enum"
        }
        struct StructNote: Notification {
            static let name = "notifications/test/struct"
        }

        let enumWire = try wireString(EnumNote.message())
        #expect(enumWire == #"{"jsonrpc":"2.0","method":"notifications/test/enum"}"#)
        let decodedEnum = try JSONDecoder().decode(Message<EnumNote>.self, from: enumWire.data(using: .utf8)!)
        #expect(decodedEnum == EnumNote.message())

        let structWire = try wireString(StructNote.message())
        #expect(structWire == #"{"jsonrpc":"2.0","method":"notifications/test/struct"}"#)
        let decodedStruct = try JSONDecoder().decode(Message<StructNote>.self, from: structWire.data(using: .utf8)!)
        #expect(decodedStruct == StructNote.message())

        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "test-server", version: "1.0"))
        try await server.start(transport: serverTransport)

        actor Recorder {
            var methods: [String] = []
            func record(_ method: String) { methods.append(method) }
        }
        let recorder = Recorder()

        let client = Client(info: .init(name: "test-client", version: "1.0"), configuration: .handshake)
        await client.addNotificationHandler(for: EnumNote.self) { message in
            await recorder.record(message.method)
        }
        await client.addNotificationHandler(for: StructNote.self) { message in
            await recorder.record(message.method)
        }
        _ = try await client.connect(transport: clientTransport)

        try await server.notify(EnumNote.message())
        try await server.notify(StructNote.message())

        let deadline = ContinuousClock.now + .seconds(30)
        while await recorder.methods.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await recorder.methods == [EnumNote.name, StructNote.name])

        await client.disconnect()
        await server.stop()
    }

    @Test("Message(_:) uses the notification's name as method and ToolListChangedNotification wire JSON is unchanged")
    func testMessageInitializerAndToolListChangedWire() throws {
        let params = TestNotification.Parameters(event: "created")
        let message = Message<TestNotification>(params)
        #expect(message.method == TestNotification.name)
        #expect(message.params == params)
        #expect(
            try wireString(message)
                == #"{"jsonrpc":"2.0","method":"test.notification","params":{"event":"created"}}"#)

        let toolListChanged = ToolListChangedNotification.message()
        #expect(
            try wireString(toolListChanged)
                == #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#)
    }
}
