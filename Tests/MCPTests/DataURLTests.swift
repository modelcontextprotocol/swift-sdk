import Foundation
import Testing

@testable import MCP

@Suite("DataURL")
struct DataURLTests {
    /// A `data:` URL, the MIME type it parses to, and its bytes.
    struct Parsed: Sendable, CustomTestStringConvertible {
        let string: String
        let mimeType: String
        let bytes: [UInt8]

        init(_ string: String, _ mimeType: String, _ bytes: [UInt8]) {
            self.string = string
            self.mimeType = mimeType
            self.bytes = bytes
        }

        init(_ string: String, _ mimeType: String, text: String) {
            self.init(string, mimeType, Array(text.utf8))
        }

        var testDescription: String { string }
    }

    static let parsed: [Parsed] = [
        // RFC 2397 §4
        Parsed("data:,A%20brief%20note", "text/plain", text: "A brief note"),
        Parsed(
            "data:image/gif;base64,R0lGODdhMAAwAPAAAAAAAP///ywAAAAAMAAw", "image/gif",
            Array(Data(base64Encoded: "R0lGODdhMAAwAPAAAAAAAP///ywAAAAAMAAw")!)),
        Parsed("data:text/plain;charset=iso-8859-7,%be%d3%be", "text/plain;charset=iso-8859-7", [0xBE, 0xD3, 0xBE]),
        Parsed(
            "data:application/vnd-xxx-query,select_vcount,fcol_from_fieldtable/local",
            "application/vnd-xxx-query", text: "select_vcount,fcol_from_fieldtable/local"),
        // Other shapes
        Parsed("data:,hello%20world", "text/plain", text: "hello world"),
        Parsed("data:;charset=utf-8,hello", "text/plain;charset=utf-8", text: "hello"),
        Parsed(
            "data:text/plain;charset=iso-8859-7,%CF%84%CE%B5%CF%83%CF%84", "text/plain;charset=iso-8859-7",
            [0xCF, 0x84, 0xCE, 0xB5, 0xCF, 0x83, 0xCF, 0x84]),
        Parsed("data:text/plain;base64,SGVsbG8=", "text/plain", text: "Hello"),
        Parsed("data:application/octet-stream,%FF%00", "application/octet-stream", [0xFF, 0x00]),
        Parsed("data:application/octet-stream;base64,/wA=", "application/octet-stream", [0xFF, 0x00]),
        Parsed("data:text/plain;charset=utf-8;base64,SGk=", "text/plain;charset=utf-8", text: "Hi"),
        Parsed("data:text/plain;base64,", "text/plain", []),
        // RFC 2045 §5.1 token characters
        Parsed("data:image/svg+xml;base64,PHN2Zy8+", "image/svg+xml", text: "<svg/>"),
        Parsed("data:application/vnd.example-v1+json,%7B%7D", "application/vnd.example-v1+json", text: "{}"),
        // Case-insensitive names
        Parsed("data:TEXT/PLAIN,hi", "text/plain", text: "hi"),
        Parsed("data:text/plain;CharSet=UTF-8;BASE64,aGk=", "text/plain;charset=UTF-8", text: "hi"),
        // Payloads starting with combining marks or joiners (UAX #29 GB9)
        Parsed("data:,\u{0301}", "text/plain", text: "\u{0301}"),
        Parsed("data:text/plain,\u{200D}x", "text/plain", text: "\u{200D}x"),
        Parsed("data:,\u{FE0F}", "text/plain", text: "\u{FE0F}"),
    ]

    @Test("Parses the RFC 2397 examples and other data: URLs", arguments: parsed)
    func parses(_ expected: Parsed) throws {
        let url = try #require(DataURL(expected.string))
        #expect(url.mimeType == expected.mimeType)
        #expect(url.data == Data(expected.bytes))
    }

    @Test(
        "Is not a data: URL",
        arguments: [
            "https://example.com",
            "data:text/plain",
            "dat:,hello",
            "",
            "data: 3 rows, 2 columns",
            "data:text,hi",
            "data:text/,hi",
            "data:/plain,hi",
            "data:text/plain extra,hi",
            "data:text/plain;charset=,hi",
            "data:text/plain;charset=utf 8,hi",
            "data:text/html; charset=utf-8,hi",
            "data:text/\u{212A},hi",
            "data:text/plain;char\u{017F}et=utf-8,hi",
            "data:;ba\u{017F}e64,aGk=",
            "data:image/png;name=a.png;base64,AA==",
            "DATA:,hi",
        ])
    func isNotADataURL(_ string: String) throws {
        #expect(DataURL(string) == nil)
        let json = try JSONEncoder().encode(string)
        #expect(try JSONDecoder().decode(Value.self, from: json) == .string(string))
    }

    @Test(
        "Rejects a malformed percent escape",
        arguments: ["data:,%", "data:,%F", "data:,%fg", "data:text/plain;charset=iso-8859-7,%be%fg%be"])
    func rejectsMalformedPercentEscape(_ string: String) {
        #expect(DataURL(string) == nil)
    }

    @Test("Base64 payloads decode leniently")
    func base64PayloadsDecodeLeniently() throws {
        #expect(DataURL("data:;base64,aGk")?.data == Data("hi".utf8))
        #expect(DataURL("data:;base64,aG k=")?.data == Data("hi".utf8))
        #expect(DataURL("data:;base64,aG\r\nk=")?.data == Data("hi".utf8))
        #expect(DataURL("data:text/plain;base64,SGVsbG8=!") == nil)
        #expect(DataURL("data:;base64,====") == nil)
        #expect(DataURL("data:;base64,-_-_") == nil)
        // Unlike the WHATWG Fetch processor, a base64 payload is not percent-decoded first.
        #expect(DataURL("data:;base64,aGk%3D") == nil)
        let empty = try #require(DataURL("data:text/plain;base64,"))
        #expect(empty.data.isEmpty)
    }

    @Test("Keeps ;base64, inside a plain payload and + as itself")
    func keepsPlainPayloadAsWritten() throws {
        let marker = try #require(DataURL("data:text/plain,hello;base64,world"))
        #expect(marker.mimeType == "text/plain")
        #expect(marker.data == Data("hello;base64,world".utf8))
        // RFC 2397 uses URL percent-encoding, not form encoding, so `+` is not a space.
        #expect(DataURL("data:,a+b%2B")?.data == Data("a+b+".utf8))
    }

    @Test("Keeps charset only for text types")
    func keepsCharsetOnlyForTextTypes() {
        #expect(DataURL("data:image/png;charset=utf-8;base64,AA==")?.mimeType == "image/png")
        #expect(DataURL("data:;charset=utf-8,hi")?.mimeType == "text/plain;charset=utf-8")
    }

    @Test("Normalizes the media type at every entry point")
    func normalizesMediaType() throws {
        let data = Data("hi".utf8)
        let upper = DataURL(data: data, mimeType: "TEXT/PLAIN")
        let lower = DataURL(data: data, mimeType: "text/plain")
        #expect(upper == lower)
        #expect(upper.hashValue == lower.hashValue)
        #expect(Set([upper, lower]).count == 1)
        #expect(DataURL(data: data, mimeType: "text/plain;Charset=UTF-8").mimeType == "text/plain;charset=UTF-8")
        #expect(DataURL("data:TEXT/Plain;CHARSET=UTF-8,hi")?.mimeType == "text/plain;charset=UTF-8")
        #expect(DataURL(data: data, mimeType: "").mimeType == "text/plain")
        #expect(DataURL(data: data, mimeType: "text/html; charset=utf-8").mimeType == "text/html;charset=utf-8")
        #expect(DataURL(data: data, mimeType: " ").mimeType == "text/plain")
        let decoded = try JSONDecoder().decode(Arguments.self, from: Data(#"{"image":"data:TEXT/PLAIN,hi"}"#.utf8))
        #expect(decoded.image.mimeType == "text/plain")
        #expect(decoded.image == lower)

        var url = DataURL(data: data, mimeType: "text/plain")
        url.mimeType = "IMAGE/PNG"
        #expect(url.mimeType == "image/png")
        #expect(url == DataURL(data: data, mimeType: "image/png"))
        url.mimeType = ""
        #expect(url.mimeType == "text/plain")
        // Lowercasing is ASCII-only so non-ASCII characters like U+212A (Kelvin sign) are preserved.
        #expect(DataURL(data: data, mimeType: "text/\u{212A}").mimeType == "text/\u{212A}")
        #expect(DataURL(data: data, mimeType: "text/plain;\u{212A}=1").mimeType == "text/plain;\u{212A}=1")
    }

    @Test("description is the normalized base64 form", arguments: parsed)
    func descriptionRoundTrips(_ expected: Parsed) throws {
        let url = try #require(DataURL(expected.string))
        #expect(url.description == "data:\(expected.mimeType);base64,\(Data(expected.bytes).base64EncodedString())")
        #expect(DataURL(url.description) == url)
    }

    @Test("description writes the normalized spelling, not the parsed one")
    func descriptionNormalizes() throws {
        #expect(String(describing: try #require(DataURL("data:TEXT/Plain,hi"))) == "data:text/plain;base64,aGk=")
        #expect(DataURL(data: Data("hi".utf8), mimeType: "TEXT/plain").description == "data:text/plain;base64,aGk=")
    }

    @Test("A media type the grammar cannot carry does not parse back, or parses to another value")
    func inexpressibleMediaTypeDoesNotRoundTrip() throws {
        let charset = DataURL(data: Data([0]), mimeType: "image/png;charset=utf-8")
        #expect(DataURL(charset.description) == DataURL(data: Data([0]), mimeType: "image/png"))
        let parameter = DataURL(data: Data([0]), mimeType: "image/png;name=a.png")
        #expect(DataURL(parameter.description) == nil)
        let space = DataURL(data: Data([0]), mimeType: "text/plain;charset=utf 8")
        #expect(DataURL(space.description) == nil)

        // A `,` ends the media type early: the rest is read as a percent-encoded payload.
        let comma = DataURL(data: Data("hi".utf8), mimeType: "a/b,c")
        #expect(comma.description == "data:a/b,c;base64,aGk=")
        let reparsed = try #require(DataURL(comma.description))
        #expect(reparsed.mimeType == "a/b")
        #expect(reparsed.data == Data("c;base64,aGk=".utf8))
    }

    @Test(
        "Whitespace around ; and = is removed, so a Content-Type spelling encodes and parses back",
        arguments: ["text/html; charset=utf-8", "TEXT/HTML ; Charset = utf-8", " text/html;\tcharset=utf-8\r\n"])
    func whitespaceAroundSeparatorsRoundTrips(_ mimeType: String) throws {
        let data = Data("hi".utf8)
        let url = DataURL(data: data, mimeType: mimeType)
        #expect(url.mimeType == "text/html;charset=utf-8")
        #expect(url == DataURL(data: data, mimeType: "text/html;charset=utf-8"))
        #expect(url.description == "data:text/html;charset=utf-8;base64,aGk=")
        #expect(DataURL(url.description) == url)

        var set = DataURL(data: data, mimeType: "image/png")
        set.mimeType = mimeType
        #expect(set.mimeType == "text/html;charset=utf-8")
        #expect(set == url)

        let json = #"{"image":"data:text/html;charset=utf-8;base64,aGk="}"#
        #expect(try wireString(Arguments(image: url)) == json)
        #expect(try JSONDecoder().decode(Arguments.self, from: Data(json.utf8)).image == url)
    }

    @Test(
        "An empty type part with charset normalizes to text/plain and round-trips",
        arguments: [";charset=utf-8", " ; Charset = utf-8 "])
    func emptyTypePartWithCharsetNormalizesToTextPlain(_ mimeType: String) throws {
        let data = Data("hi".utf8)
        let url = DataURL(data: data, mimeType: mimeType)
        #expect(url.mimeType == "text/plain;charset=utf-8")
        #expect(url == DataURL(data: data, mimeType: "text/plain;charset=utf-8"))
        #expect(url == DataURL("data:;charset=utf-8,hi"))
        #expect(url.description == "data:text/plain;charset=utf-8;base64,aGk=")
        #expect(DataURL(url.description) == url)

        var mutated = DataURL(data: data, mimeType: "image/png")
        mutated.mimeType = mimeType
        #expect(mutated.mimeType == "text/plain;charset=utf-8")
        #expect(mutated == url)

        let json = #"{"image":"data:text/plain;charset=utf-8;base64,aGk="}"#
        #expect(try wireString(Arguments(image: url)) == json)
        #expect(try JSONDecoder().decode(Arguments.self, from: Data(json.utf8)).image == url)
    }

    @Test(
        "Encoding a media type that does not read back throws instead of changing the value",
        arguments: [
            "image/png;charset=utf-8", "image/png;name=a.png", ";name=a.png", "text/plain;charset=utf 8",
            "text/html; charset=utf 8", "text /html", "a/b,c", "text", "text/\u{212A}", "text/plain;\u{212A}=1",
        ])
    func encodingInexpressibleMediaTypeThrows(_ mimeType: String) throws {
        let url = DataURL(data: Data("secret".utf8), mimeType: mimeType)
        let error = try #require(throws: EncodingError.self) { try JSONEncoder().encode(Arguments(image: url)) }
        guard case .invalidValue(let value, let context) = error else {
            Issue.record("Expected invalidValue, got \(error)")
            return
        }
        #expect(value as? String == url.mimeType)
        #expect(context.codingPath.map(\.stringValue) == ["image"])
        #expect(!String(describing: error).contains(Data("secret".utf8).base64EncodedString()))
    }

    struct Arguments: Codable, Equatable {
        var image: DataURL
    }

    @Test("Codes as a JSON string")
    func codesAsJSONString() throws {
        let json = #"{"image":"data:image/png;base64,iVBORw=="}"#
        let arguments = try JSONDecoder().decode(Arguments.self, from: Data(json.utf8))
        #expect(arguments.image.mimeType == "image/png")
        #expect(arguments.image.data == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(try wireString(arguments) == json)
        #expect(try JSONDecoder().decode(Arguments.self, from: JSONEncoder().encode(arguments)) == arguments)
    }

    @Test("Decoding a string that is not a data: URL throws dataCorrupted")
    func decodingNonDataURLThrowsDataCorrupted() throws {
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(Arguments.self, from: Data(#"{"image":"https://x"}"#.utf8))
        }
        guard case .dataCorrupted = error else {
            Issue.record("Expected dataCorrupted, got \(error)")
            return
        }
        #expect(codingPath(of: error) == ["image"])
    }

    @Test("Decoding a value that is not a string throws typeMismatch")
    func decodingNonStringThrowsTypeMismatch() throws {
        let error = try #require(throws: DecodingError.self) {
            try JSONDecoder().decode(Arguments.self, from: Data(#"{"image":3}"#.utf8))
        }
        guard case .typeMismatch = error else {
            Issue.record("Expected typeMismatch, got \(error)")
            return
        }
    }

    @Test("Large base64 and percent-encoded payloads parse cleanly without backtracking")
    func largePayloadsParseAccurately() throws {
        let rawBinary = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let base64URL = "data:application/octet-stream;base64,\(rawBinary.base64EncodedString())"
        let parsedBase64 = try #require(DataURL(base64URL))
        #expect(parsedBase64.mimeType == "application/octet-stream")
        #expect(parsedBase64.data == rawBinary)

        // Mix unescaped bytes and %XX escapes across 512 KiB.
        let chunk = "hello%20world%00%FF+plain,"
        let repeats = 20_000
        let percentURL = "data:text/plain;charset=utf-8," + String(repeating: chunk, count: repeats)
        let parsedPercent = try #require(DataURL(percentURL))
        #expect(parsedPercent.mimeType == "text/plain;charset=utf-8")
        let expectedChunk = Data("hello world".utf8) + Data([0x00, 0xFF]) + Data("+plain,".utf8)
        #expect(parsedPercent.data.count == expectedChunk.count * repeats)
        #expect(parsedPercent.data.prefix(expectedChunk.count) == expectedChunk)
        #expect(parsedPercent.data.suffix(expectedChunk.count) == expectedChunk)
    }
}
