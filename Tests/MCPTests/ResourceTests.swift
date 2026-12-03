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

    @Test("ResourceSubscribe parameters validation")
    func testResourceSubscribeParameters() throws {
        let params = ResourceSubscribe.Parameters(uri: "file://test.txt")
        #expect(params.uri == "file://test.txt")
    }

    @Test("resources/subscribe and resources/unsubscribe parameters encode as the uri alone")
    func testSubscriptionParametersWire() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let subscribe = try encoder.encode(ResourceSubscribe.Parameters(uri: "test://a"))
        let unsubscribe = try encoder.encode(ResourceUnsubscribe.Parameters(uri: "test://a"))
        #expect(String(decoding: subscribe, as: UTF8.self) == #"{"uri":"test://a"}"#)
        #expect(String(decoding: unsubscribe, as: UTF8.self) == #"{"uri":"test://a"}"#)
        let decoded = try JSONDecoder().decode(ResourceUnsubscribe.Parameters.self, from: unsubscribe)
        #expect(decoded == ResourceUnsubscribe.Parameters(uri: "test://a"))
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
        ])
    func lenientDecode(encoded: String, decoded: String) throws {
        #expect(Data(lenientBase64Encoded: encoded) == Data(decoded.utf8))
    }

    // Foundation disagrees between Darwin and Linux on "====" (one zero byte or
    // empty) and on "YQ==YQ==" with .ignoreUnknownCharacters (one byte or nil);
    // the grammar check refuses both on every platform.
    @Test(
        "Lenient base64 refuses what is not base64",
        arguments: ["a", "YQ=", "====", "aG=k", "aGk=!", "-_-_", "YQ==YQ==", "aGk=\u{00A0}", "YQ===", "=", "aGk=="])
    func lenientRefuse(encoded: String) {
        #expect(Data(lenientBase64Encoded: encoded) == nil)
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
        let meta = Metadata(additionalFields: ["vendor.example/k": "v"])
        let text = Resource.Content(uri: "u", mimeType: "text/plain", body: .text("hi"), _meta: meta)
        #expect(text == .text("hi", uri: "u", mimeType: "text/plain", _meta: meta))
        let blob = Resource.Content(uri: "u", body: .blob(Data([1])))
        #expect(blob == .binary(Data([1]), uri: "u"))
        #expect(blob.mimeType == nil)
        #expect(blob._meta == nil)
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
        let content = Resource.Content(uri: "file:///x", mimeType: "x/y", body: body)
        #expect(try JSONDecoder().decode(Resource.Content.self, from: JSONEncoder().encode(content)) == content)
    }

    @Test("Deprecated 0.12.1 Resource.Content and content-block shims forward cleanly")
    @available(*, deprecated, message: "Tests the deprecated 0.12.1 compatibility shims")
    func deprecatedContentShims() {
        let textResource = Resource.Content.text("hello", uri: "file:///a.txt")
        #expect(textResource.text == "hello")
        #expect(textResource.blob == nil)

        let blobResource = Resource.Content.binary(Data("hi".utf8), uri: "file:///a.bin")
        #expect(blobResource.text == nil)
        #expect(blobResource.blob == "aGk=")

        let bytes = Data("hi".utf8)
        let annotations = Resource.Annotations(audience: [.user])
        let meta = Metadata(additionalFields: ["vendor.example/k": "v"])

        let toolImage: Tool.Content = .image(data: "aGk=", mimeType: "image/png", annotations: annotations, _meta: meta)
        #expect(toolImage == .image(bytes, mimeType: "image/png", annotations: annotations, _meta: meta))
        let toolImageDefault: Tool.Content = .image(data: "aGk=", mimeType: "image/png")
        #expect(toolImageDefault == .image(bytes, mimeType: "image/png"))
        let toolImageInvalid: Tool.Content = .image(data: "!!!", mimeType: "image/png")
        #expect(toolImageInvalid == .image(Data(), mimeType: "image/png"))

        let toolAudio: Tool.Content = .audio(data: "aGk=", mimeType: "audio/wav", annotations: annotations, _meta: meta)
        #expect(toolAudio == .audio(bytes, mimeType: "audio/wav", annotations: annotations, _meta: meta))
        let toolAudioInvalid: Tool.Content = .audio(data: "!!!", mimeType: "audio/wav")
        #expect(toolAudioInvalid == .audio(Data(), mimeType: "audio/wav"))

        let promptImage: Prompt.Message.Content = .image(data: "aGk=", mimeType: "image/png")
        #expect(promptImage == .image(bytes, mimeType: "image/png"))
        let promptAudio: Prompt.Message.Content = .audio(data: "aGk=", mimeType: "audio/wav")
        #expect(promptAudio == .audio(bytes, mimeType: "audio/wav"))
        let promptInvalid: Prompt.Message.Content = .image(data: "!!!", mimeType: "image/png")
        #expect(promptInvalid == .image(Data(), mimeType: "image/png"))

        let samplingContentImage: Sampling.Message.Content = .image(data: "aGk=", mimeType: "image/png")
        #expect(samplingContentImage == .image(bytes, mimeType: "image/png"))
        let samplingContentAudio: Sampling.Message.Content = .audio(data: "aGk=", mimeType: "audio/wav")
        #expect(samplingContentAudio == .audio(bytes, mimeType: "audio/wav"))

        let samplingBlockImage: Sampling.Message.Content.ContentBlock = .image(data: "aGk=", mimeType: "image/png")
        #expect(samplingBlockImage == .image(bytes, mimeType: "image/png"))
        let samplingBlockAudio: Sampling.Message.Content.ContentBlock = .audio(data: "aGk=", mimeType: "audio/wav")
        #expect(samplingBlockAudio == .audio(bytes, mimeType: "audio/wav"))

        let toolResultBlockImage: Sampling.ToolResultContent.ContentBlock = .image(data: "aGk=", mimeType: "image/png")
        #expect(toolResultBlockImage == .image(bytes, mimeType: "image/png"))
        let toolResultBlockAudio: Sampling.ToolResultContent.ContentBlock = .audio(data: "aGk=", mimeType: "audio/wav")
        #expect(toolResultBlockAudio == .audio(bytes, mimeType: "audio/wav"))
    }
}
