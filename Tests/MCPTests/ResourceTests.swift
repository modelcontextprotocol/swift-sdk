import Foundation
import Testing

@testable import MCP

@Suite("Resource Tests")
struct ResourceTests {
    @Test("Resource initialization with valid parameters")
    func testResourceInitialization() throws {
        let resource = Resource(
            name: "test_resource",
            uri: "file://test.txt",
            title: "Test Resource Title",
            description: "A test resource",
            mimeType: "text/plain",
            size: 1024
        )

        #expect(resource.name == "test_resource")
        #expect(resource.uri == "file://test.txt")
        #expect(resource.title == "Test Resource Title")
        #expect(resource.description == "A test resource")
        #expect(resource.mimeType == "text/plain")
        #expect(resource.size == 1024)
    }

    @Test("Resource encoding and decoding")
    func testResourceEncodingDecoding() throws {
        let resource = Resource(
            name: "test_resource",
            uri: "file://test.txt",
            title: "Test Resource Title",
            description: "Test resource description",
            mimeType: "text/plain",
            size: 512
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(resource)
        let decoded = try decoder.decode(Resource.self, from: data)

        #expect(decoded.name == resource.name)
        #expect(decoded.uri == resource.uri)
        #expect(decoded.title == resource.title)
        #expect(decoded.description == resource.description)
        #expect(decoded.mimeType == resource.mimeType)
        #expect(decoded.size == resource.size)
    }

    @Test("Resource.Content text initialization and encoding")
    func testResourceContentTextEncoding() throws {
        let content = Resource.Content.text(
            "Hello, world!", uri: "file://test.txt", mimeType: "text/plain")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let decoded = try decoder.decode(Resource.Content.self, from: data)

        #expect(decoded.uri == "file://test.txt")
        #expect(decoded.mimeType == "text/plain")
        #expect(decoded.body == .text("Hello, world!"))
    }

    @Test("Resource.Content binary initialization and encoding")
    func testResourceContentBinaryEncoding() throws {
        let binaryData = "Test binary data".data(using: .utf8)!
        let content = Resource.Content.binary(
            binaryData, uri: "file://test.bin", mimeType: "application/octet-stream")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(content)
        let decoded = try decoder.decode(Resource.Content.self, from: data)

        #expect(decoded.uri == "file://test.bin")
        #expect(decoded.mimeType == "application/octet-stream")
        #expect(decoded.body == .blob(binaryData))
    }

    @Test("ListResources parameters validation")
    func testListResourcesParameters() throws {
        let params = ListResources.Parameters(cursor: "next_page")
        #expect(params.cursor == "next_page")

        let emptyParams = ListResources.Parameters()
        #expect(emptyParams.cursor == nil)
    }

    @Test("ListResources request decoding with omitted params")
    func testListResourcesRequestDecodingWithOmittedParams() throws {
        // Test decoding when params field is omitted
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","method":"resources/list"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<ListResources>.self, from: data)

        #expect(decoded.id == "test-id")
        #expect(decoded.method == ListResources.name)
    }

    @Test("ListResources request decoding with null params")
    func testListResourcesRequestDecodingWithNullParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","method":"resources/list","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<ListResources>.self, from: data)

        #expect(decoded.id == "test-id")
        #expect(decoded.method == ListResources.name)
    }

    @Test("ListResources result validation")
    func testListResourcesResult() throws {
        let resources = [
            Resource(name: "resource1", uri: "file://test1.txt"),
            Resource(name: "resource2", uri: "file://test2.txt"),
        ]

        let result = ListResources.Result(resources: resources, nextCursor: "next_page")
        #expect(result.resources.count == 2)
        #expect(result.resources[0].name == "resource1")
        #expect(result.resources[1].name == "resource2")
        #expect(result.nextCursor == "next_page")
    }

    @Test("ReadResource parameters validation")
    func testReadResourceParameters() throws {
        let params = ReadResource.Parameters(uri: "file://test.txt")
        #expect(params.uri == "file://test.txt")
    }

    @Test("ReadResource result validation")
    func testReadResourceResult() throws {
        let contents = [
            Resource.Content.text("Content 1", uri: "file://test1.txt"),
            Resource.Content.text("Content 2", uri: "file://test2.txt"),
        ]

        let result = ReadResource.Result(contents: contents)
        #expect(result.contents.count == 2)
    }

    @Test("SubscribeToResource parameters validation")
    func testSubscribeToResourceParameters() throws {
        let params = SubscribeToResource.Parameters(uri: "file://test.txt")
        #expect(params.uri == "file://test.txt")
    }

    @Test("resources/subscribe and resources/unsubscribe parameters encode as the uri alone")
    func testSubscriptionParametersWire() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let subscribe = try encoder.encode(SubscribeToResource.Parameters(uri: "test://a"))
        let unsubscribe = try encoder.encode(UnsubscribeFromResource.Parameters(uri: "test://a"))
        #expect(String(decoding: subscribe, as: UTF8.self) == #"{"uri":"test://a"}"#)
        #expect(String(decoding: unsubscribe, as: UTF8.self) == #"{"uri":"test://a"}"#)
        let decoded = try JSONDecoder().decode(UnsubscribeFromResource.Parameters.self, from: unsubscribe)
        #expect(decoded == UnsubscribeFromResource.Parameters(uri: "test://a"))
    }

    @Test("resources/subscribe and resources/unsubscribe parameters round-trip with _meta")
    func testSubscriptionParametersMetaWire() throws {
        let meta = Metadata(fields: ["k": "v"])
        let subscribe = SubscribeToResource.Parameters(uri: "a", meta: meta)
        let subscribeWire = try wireString(subscribe)
        #expect(subscribeWire == #"{"_meta":{"k":"v"},"uri":"a"}"#)
        let decodedSubscribe = try JSONDecoder().decode(
            SubscribeToResource.Parameters.self, from: Data(subscribeWire.utf8))
        #expect(decodedSubscribe == subscribe)

        let unsubscribe = UnsubscribeFromResource.Parameters(uri: "a", meta: meta)
        let unsubscribeWire = try wireString(unsubscribe)
        #expect(unsubscribeWire == #"{"_meta":{"k":"v"},"uri":"a"}"#)
        let decodedUnsubscribe = try JSONDecoder().decode(
            UnsubscribeFromResource.Parameters.self, from: Data(unsubscribeWire.utf8))
        #expect(decodedUnsubscribe == unsubscribe)

        // Outer Request.meta merges into params._meta via MetaMergingParameters, with own keys winning.
        let subReq = SubscribeToResource.request(
            SubscribeToResource.Parameters(uri: "a", meta: Metadata(fields: ["k": "own"])),
            id: 1,
            meta: Metadata(fields: ["k": "outer", "outerOnly": "yes"]))
        let subJSON = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(subReq))
        let subMeta = subJSON.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(subMeta?["k"] == .string("own"))
        #expect(subMeta?["outerOnly"] == .string("yes"))

        let unsubReq = UnsubscribeFromResource.request(
            UnsubscribeFromResource.Parameters(uri: "a", meta: Metadata(fields: ["k": "own"])),
            id: 2,
            meta: Metadata(fields: ["k": "outer", "outerOnly": "yes"]))
        let unsubJSON = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(unsubReq))
        let unsubMeta = unsubJSON.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(unsubMeta?["k"] == .string("own"))
        #expect(unsubMeta?["outerOnly"] == .string("yes"))

        let ref = Resource.Reference(uri: "file:///a.txt")
        #expect(ref == ResourceReference(uri: "file:///a.txt"))
    }

    @Test("ResourceUpdatedNotification parameters validation")
    func testResourceUpdatedNotification() throws {
        let params = ResourceUpdatedNotification.Parameters(uri: "file://test.txt")
        #expect(params.uri == "file://test.txt")
        #expect(ResourceUpdatedNotification.name == "notifications/resources/updated")
    }

    @Test("ResourceListChangedNotification name validation")
    func testResourceListChangedNotification() throws {
        #expect(ResourceListChangedNotification.name == "notifications/resources/list_changed")
    }
}

@Suite("Base64 payloads")
struct Base64PayloadTests {
    @Test(
        "Lenient base64 decodes what other SDKs send",
        arguments: [
            ("aGk=", "hi"), ("aGk", "hi"), ("aG\nk=", "hi"), (" aGk= ", "hi"), ("aGVs\r\nbG8=", "hello"),
            ("YR==", "a"), ("", ""), ("YQ==\n", "a"), ("YWJj\r\nZGVm", "abcdef"), ("\tYQ\u{0C}==", "a"),
            ("YQ", "a"), ("YWI", "ab"), ("YWJj", "abc"), ("YWJjZA", "abcd"), ("YWJjZGU", "abcde"),
            ("YQ= =", "a"), ("YQ== \t\r\n", "a"), ("aGk\n=", "hi"), ("   \t\r\n ", ""),
        ])
    func lenientDecode(encoded: String, decoded: String) throws {
        #expect(Data(lenientBase64Encoded: encoded) == Data(decoded.utf8))
    }

    // Foundation disagrees between Darwin and Linux on "====" (one zero byte or
    // empty) and on "YQ==YQ==" with .ignoreUnknownCharacters (one byte or nil);
    // the grammar check refuses both on every platform.
    @Test(
        "Lenient base64 refuses what is not base64",
        arguments: [
            "a", "YQ=", "====", "aG=k", "aGk=!", "-_-_", "YQ==YQ==", "aGk=\u{00A0}", "YQ===", "=", "aGk==",
            "A===", "YQ==\nA", "aGk=\n=", "YQ=A", "YWJjZA===", "YWJjZ", "YWJj!",
        ])
    func lenientRefuse(encoded: String) {
        #expect(Data(lenientBase64Encoded: encoded) == nil)
    }

    @Test("Lenient base64 decodes large wrapped payloads accurately across fast-path quanta")
    func largeWrappedBase64() throws {
        let original = Data((0..<100_003).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 3) })
        let wrapped = original.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn])
        #expect(Data(lenientBase64Encoded: wrapped) == original)
    }

    @Test("Lenient base64 accepts a Substring")
    func substring() {
        let header = "data:;base64,aGk"
        let payload = header[header.index(after: header.firstIndex(of: ",")!)...]
        #expect(Data(lenientBase64Encoded: payload) == Data("hi".utf8))
    }

    @Test("Base64 encodes standard and padded, without line breaks")
    func strictEncode() throws {
        let long = try wireString(Resource.Content.binary(Data(repeating: 0x01, count: 60), uri: "u"))
        let blob = try #require(try JSONDecoder().decode([String: String].self, from: Data(long.utf8))["blob"])
        #expect(blob.count == 80)
        #expect(!blob.contains("\n"))
        #expect(!long.contains("\\n"))
        #expect(try wireString(Resource.Content.binary(Data([0xFF, 0xFE, 0xFD, 0x00]), uri: "u")).contains(#""blob":"//79AA==""#))
    }
}

@Suite("Resource contents body")
struct ResourceContentsBodyTests {
    private func decode(_ json: String) throws -> Resource.Content {
        try JSONDecoder().decode(Resource.Content.self, from: Data(json.utf8))
    }

    @Test("A text item encodes text and no blob")
    func textGolden() throws {
        let content = Resource.Content.text("hi", uri: "file:///a.txt", mimeType: "text/plain")
        #expect(try wireString(content) == #"{"mimeType":"text/plain","text":"hi","uri":"file:///a.txt"}"#)
    }

    @Test("A binary item encodes standard padded base64 in blob")
    func binaryGolden() throws {
        let content = Resource.Content.binary(Data([0xFF, 0xFE, 0xFD, 0x00]), uri: "file:///b.bin")
        #expect(try wireString(content) == #"{"blob":"//79AA==","uri":"file:///b.bin"}"#)
        #expect(try wireString(Resource.Content.binary(Data(), uri: "u")) == #"{"blob":"","uri":"u"}"#)
    }

    @Test("The body initializer and the factories make the same item")
    func bodyInitializer() throws {
        let meta = Metadata(fields: ["vendor.example/k": "v"])
        let text = Resource.Content(uri: "u", body: .text("hi"), mimeType: "text/plain", meta: meta)
        #expect(text == .text("hi", uri: "u", mimeType: "text/plain", meta: meta))
        let blob = Resource.Content(uri: "u", body: .blob(Data([1])))
        #expect(blob == .binary(Data([1]), uri: "u"))
        #expect(blob.mimeType == nil)
        #expect(blob.meta == nil)
        #expect(try wireString(text) == #"{"_meta":{"vendor.example/k":"v"},"mimeType":"text/plain","text":"hi","uri":"u"}"#)
    }

    @Test("Contents decode to their body")
    func decodeBody() throws {
        #expect(try decode(#"{"uri":"u","blob":"aGk="}"#).body == .blob(Data("hi".utf8)))
        #expect(try decode(#"{"uri":"u","text":"","blob":null}"#).body == .text(""))
        #expect(try decode(#"{"uri":"u","text":null,"blob":"aGk="}"#).body == .blob(Data("hi".utf8)))
        #expect(try decode(#"{"uri":"u","blob":""}"#).body == .blob(Data()))
        #expect(try decode(#"{"uri":"u","blob":"aG\nk"}"#).body == .blob(Data("hi".utf8)))
    }

    @Test(
        "Contents with neither, both, or a non-base64 blob fail",
        arguments: [
            (#"{"uri":"u"}"#, "text"), (#"{"uri":"u","blob":null}"#, "text"),
            (#"{"uri":"u","text":"a","blob":"aGk="}"#, "blob"), (#"{"uri":"u","blob":"a"}"#, "blob"),
            (#"{"uri":"u","blob":"aGk=!"}"#, "blob"), (#"{"uri":"u","blob":"===="}"#, "blob"),
            (#"{"uri":"u","blob":"-_-_"}"#, "blob"),
        ])
    func malformed(json: String, key: String) throws {
        let error = try #require(throws: DecodingError.self) { try decode(json) }
        guard case .dataCorrupted = error else {
            Issue.record("Expected dataCorrupted, got \(error)")
            return
        }
        #expect(codingPath(of: error) == [key])
    }

    @Test("A blob error names the key, not the payload")
    func errorWithoutPayload() throws {
        let error = try #require(throws: DecodingError.self) { try decode(#"{"uri":"u","blob":"secret!"}"#) }
        guard case .dataCorrupted(let context) = error else {
            Issue.record("Expected dataCorrupted, got \(error)")
            return
        }
        #expect(context.debugDescription == "blob is not base64")
    }

    @Test("An embedded resource without text or blob fails its tool result")
    func embeddedFails() throws {
        let json = #"{"content":[{"type":"resource","resource":{"uri":"u"}}]}"#
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(CallTool.Result.self, from: Data(json.utf8))
        }
        #expect(codingPath(of: error) == ["content", "0", "resource", "text"])
    }

    @Test("Both bodies round-trip", arguments: [Resource.Content.Body.text("é\n"), .blob(Data([0, 1, 0xFF]))])
    func roundTrip(body: Resource.Content.Body) throws {
        let content = Resource.Content(uri: "file:///x", body: body, mimeType: "x/y")
        #expect(try JSONDecoder().decode(Resource.Content.self, from: JSONEncoder().encode(content)) == content)
    }
}
