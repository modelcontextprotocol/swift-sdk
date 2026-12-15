import Foundation
import Testing

@testable import MCP

@Suite("MCPJSON Conformance & Differential Tests")
struct MCPJSONTests {
    // MARK: - MCPJSON Helpers

    @Test("makeEncoder and makeSortedEncoder omit slash escaping and preserve deterministic key order")
    func encoderConfiguration() throws {
        struct Sample: Encodable {
            let z: String
            let a: [String: String]
        }
        let sample = Sample(
            z: "https://example.com/a/b",
            a: ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "b64": "a/b+c=="])

        let plain = String(decoding: try MCPJSON.makeEncoder().encode(sample), as: UTF8.self)
        #expect(!plain.contains(#"\/"#))
        #expect(plain.contains("https://example.com/a/b"))
        #expect(plain.contains("io.modelcontextprotocol/protocolVersion"))

        let sorted = String(decoding: try MCPJSON.makeSortedEncoder().encode(sample), as: UTF8.self)
        #expect(
            sorted
                == #"{"a":{"b64":"a/b+c==","io.modelcontextprotocol/protocolVersion":"2026-07-28"},"z":"https://example.com/a/b"}"#
        )
    }

    @Test("firstNonWhitespaceByte skips only RFC 8259 whitespace and handles slices")
    func firstNonWhitespaceByteEdges() {
        #expect(MCPJSON.firstNonWhitespaceByte(in: Data()) == nil)
        #expect(MCPJSON.firstNonWhitespaceByte(in: Data(" \t\n\r ".utf8)) == nil)
        #expect(MCPJSON.firstNonWhitespaceByte(in: Data(" \t\r\n{\"a\":1}".utf8)) == 0x7B)
        #expect(MCPJSON.firstNonWhitespaceByte(in: Data("\n  [1,2]".utf8)) == 0x5B)

        // Form feed (0x0C) and vertical tab (0x0B) are NOT RFC 8259 whitespace.
        #expect(MCPJSON.firstNonWhitespaceByte(in: Data([0x20, 0x0C, 0x7B])) == 0x0C)
        #expect(MCPJSON.firstNonWhitespaceByte(in: Data([0x09, 0x0B, 0x7B])) == 0x0B)

        // Non-zero startIndex slice.
        let backing = Data("XXXX \t{\"ok\":true}".utf8)
        let slice = backing[4...]
        #expect(slice.startIndex == 4)
        #expect(MCPJSON.firstNonWhitespaceByte(in: slice) == 0x7B)
    }

    @Test(
        "encodeID round-trips through JSONDecoder without escaping slashes",
        arguments: [
            ID.number(0),
            ID.number(-1),
            ID.number(42),
            ID.number(Int.max),
            ID.number(Int.min),
            ID.string(""),
            ID.string("simple-id_123"),
            ID.string("path/with/slashes"),
            ID.string("quote\"and\\backslash"),
            ID.string("line1\nline2\t\r\0end"),
            ID.string("unicode-café-日本語-🚀"),
        ])
    func encodeIDRoundTrips(_ id: ID) throws {
        let encoded = MCPJSON.encodeID(id)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains(#"\/"#))
        let decoded = try JSONDecoder().decode(ID.self, from: encoded)
        #expect(decoded == id)
    }

    @Test("Data.firstByteIndex(of:) matches firstIndex across boundaries and large buffers")
    func firstByteIndexBoundaries() {
        #expect(Data().firstByteIndex(of: 0x0A) == nil)
        #expect(Data([0x0A]).firstByteIndex(of: 0x0A) == 0)
        #expect(Data([0x0B]).firstByteIndex(of: 0x0A) == nil)

        var large = Data(repeating: UInt8(ascii: "x"), count: 65_536)
        large[65_535] = 0x0A
        #expect(large.firstByteIndex(of: 0x0A) == 65_535)

        let slice = large[32_768...]
        #expect(slice.startIndex == 32_768)
        #expect(slice.firstByteIndex(of: 0x0A) == 65_535)
        #expect(slice.firstByteIndex(of: UInt8(ascii: "y")) == nil)
    }

    // MARK: - TopLevelJSONScanner RFC 8259 Grammar

    @Test(
        "TopLevelJSONScanner parses strict integer and string IDs across bounds",
        arguments: [
            (#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#, ID.number(0)),
            (#"{"jsonrpc":"2.0","id":-0,"method":"ping"}"#, ID.number(0)),
            (#"{"jsonrpc":"2.0","id":9223372036854775807,"method":"ping"}"#, ID.number(Int.max)),
            (#"{"jsonrpc":"2.0","id":-9223372036854775808,"method":"ping"}"#, ID.number(Int.min)),
            (#"{"jsonrpc":"2.0","id":"","method":"ping"}"#, ID.string("")),
            (#"{"jsonrpc":"2.0","id":"a\"b\\c\u0041","method":"ping"}"#, ID.string("a\"b\\cA")),
        ])
    func strictIDBoundaries(_ json: String, expectedID: ID) throws {
        let scanned = try #require(TopLevelJSONScanner.scan(Data(json.utf8)))
        #expect(scanned.hasID)
        #expect(!scanned.idIsNull)
        #expect(scanned.id == expectedID)
        #expect(scanned.idValueRange != nil)
    }

    @Test(
        "TopLevelJSONScanner falls back (returns nil) on non-strict or invalid IDs",
        arguments: [
            #"{"jsonrpc":"2.0","id":9223372036854775808,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":-9223372036854775809,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1.0,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1e2,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":01,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":-01,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":[],"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":{},"method":"ping"}"#,
        ])
    func nonStrictIDsFallBack(_ json: String) {
        #expect(TopLevelJSONScanner.scan(Data(json.utf8)) == nil)
    }

    @Test("TopLevelJSONScanner handles null id on error responses")
    func nullIDErrorResponse() throws {
        let json = Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#.utf8)
        let scanned = try #require(TopLevelJSONScanner.scan(json))
        #expect(scanned.jsonrpcIs2_0)
        #expect(scanned.hasID)
        #expect(scanned.idIsNull)
        #expect(scanned.id == nil)
        #expect(scanned.hasError)
        #expect(scanned.errorCode == -32700)
        #expect(scanned.idValueRange != nil)
    }

    @Test("TopLevelJSONScanner rejects every unescaped control byte 0x00...0x1F at every SWAR lane offset 0...15")
    func controlBytesAtEverySWAROffset() {
        for offset in 0..<16 {
            let prefix = String(repeating: "a", count: offset)
            for ctrl in UInt8(0x00)...UInt8(0x1F) {
                var data = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"\(prefix)".utf8)
                data.append(ctrl)
                data.append(contentsOf: "tail\"}".utf8)
                #expect(
                    TopLevelJSONScanner.scan(data) == nil,
                    "Expected nil for control byte 0x\(String(ctrl, radix: 16)) at offset \(offset)")
            }
        }
    }

    @Test("TopLevelJSONScanner validates strict RFC 3629 UTF-8 boundaries in keys and values")
    func strictUTF8Boundaries() {
        // Valid UTF-8 boundary code points across 2-, 3-, and 4-byte encodings
        // (including after an 8-byte ASCII prefix so the SWAR handoff is exercised).
        let validSequences: [[UInt8]] = [
            [0xC2, 0x80], // U+0080 (min 2-byte)
            [0xDF, 0xBF], // U+07FF (max 2-byte)
            [0xE0, 0xA0, 0x80], // U+0800 (min 3-byte)
            [0xED, 0x9F, 0xBF], // U+D7FF (just before surrogates)
            [0xEE, 0x80, 0x80], // U+E000 (just after surrogates)
            [0xEF, 0xBF, 0xBF], // U+FFFF (max 3-byte)
            [0xF0, 0x90, 0x80, 0x80], // U+10000 (min 4-byte)
            [0xF4, 0x8F, 0xBF, 0xBF], // U+10FFFF (max Unicode scalar)
        ]
        for seq in validSequences {
            for prefix in ["", "12345678"] {
                var valData = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"\(prefix)".utf8)
                valData.append(contentsOf: seq)
                valData.append(contentsOf: "\"}".utf8)
                #expect(TopLevelJSONScanner.scan(valData) != nil)

                var keyData = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"k\(prefix)".utf8)
                keyData.append(contentsOf: seq)
                keyData.append(contentsOf: "\":true}".utf8)
                #expect(TopLevelJSONScanner.scan(keyData) != nil)
            }
        }

        // Invalid UTF-8 sequences: lone continuations, overlongs, UTF-8 encoded surrogates, > U+10FFFF, truncated.
        let invalidSequences: [[UInt8]] = [
            [0x80],
            [0xBF],
            [0xC0, 0xAF], // overlong '/'
            [0xC1, 0xBF], // overlong 2-byte
            [0xC2], // truncated 2-byte
            [0xE0, 0x9F, 0x80], // overlong 3-byte
            [0xE0, 0xA0], // truncated 3-byte
            [0xED, 0xA0, 0x80], // UTF-8 encoded U+D800 surrogate
            [0xED, 0xBF, 0xBF], // UTF-8 encoded U+DFFF surrogate
            [0xF0, 0x8F, 0x80, 0x80], // overlong 4-byte
            [0xF0, 0x90, 0x80], // truncated 4-byte
            [0xF4, 0x90, 0x80, 0x80], // U+110000 (> max Unicode)
            [0xF5, 0x80, 0x80, 0x80],
            [0xFE],
            [0xFF],
        ]
        for seq in invalidSequences {
            for prefix in ["", "12345678"] {
                var valData = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"\(prefix)".utf8)
                valData.append(contentsOf: seq)
                valData.append(contentsOf: "\"}".utf8)
                #expect(TopLevelJSONScanner.scan(valData) == nil)

                var keyData = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"k\(prefix)".utf8)
                keyData.append(contentsOf: seq)
                keyData.append(contentsOf: "\":true}".utf8)
                #expect(TopLevelJSONScanner.scan(keyData) == nil)
            }
        }
    }

    @Test(
        "TopLevelJSONScanner rejects malformed JSON syntax, escapes, numbers, and literals",
        arguments: [
            "",
            "   \t\r\n  ",
            "null",
            "true",
            "123",
            "\"hello\"",
            "[1,2,3]",
            #"{"jsonrpc":"2.0",}"#,
            #"{"jsonrpc":"2.0" "id":1}"#,
            #"{"jsonrpc" "2.0"}"#,
            #"{"jsonrpc":"2.0","id":1"#,
            #"{"jsonrpc":"2.0","id":1,"result":[1,2,]}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"a":1,}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\a"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\x20"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\u12"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\u123G"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\uD800"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\uDBFF"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\uDC00"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\uDFFF"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\uD800\u0041"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"unterminated"#,
            #"{"jsonrpc":"2.0","id":1,"result":"trailing\"#,
            #"{"jsonrpc":"2.0","id":1,"result":+1}"#,
            #"{"jsonrpc":"2.0","id":1,"result":.5}"#,
            #"{"jsonrpc":"2.0","id":1,"result":1.}"#,
            #"{"jsonrpc":"2.0","id":1,"result":1e}"#,
            #"{"jsonrpc":"2.0","id":1,"result":1e+}"#,
            #"{"jsonrpc":"2.0","id":1,"result":-}"#,
            #"{"jsonrpc":"2.0","id":1,"result":-01}"#,
            #"{"jsonrpc":"2.0","id":1,"result":NaN}"#,
            #"{"jsonrpc":"2.0","id":1,"result":Infinity}"#,
            #"{"jsonrpc":"2.0","id":1,"result":tru}"#,
            #"{"jsonrpc":"2.0","id":1,"result":fals}"#,
            #"{"jsonrpc":"2.0","id":1,"result":nul}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":1,"code":2}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"\u006eame":"x"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"_meta":{"\u006b":"v"}}}"#,
        ])
    func rejectsMalformedSyntax(_ json: String) {
        #expect(TopLevelJSONScanner.scan(Data(json.utf8), inspectParams: true) == nil)
    }

    @Test("TopLevelJSONScanner enforces maxDepth boundary matching JSONDecoder (512 total containers)")
    func maxDepthBoundary() throws {
        // Decode into a minimal struct rather than recursive `Value` so 512-deep Debug
        // tests don't overflow the 512 KiB cooperative-pool thread stack while still
        // exercising JSONDecoder's full-document 512-container nesting limit.
        struct Envelope: Decodable { let jsonrpc: String }
        let decoder = JSONDecoder()

        // Root `{` is 1 open container: 511 nested arrays reach 512 total containers (both empty and with leaf).
        let arrays511Empty = String(repeating: "[", count: 511) + String(repeating: "]", count: 511)
        let atLimitEmpty = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(arrays511Empty.utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(atLimitEmpty) != nil)
        _ = try decoder.decode(Envelope.self, from: atLimitEmpty)

        let arrays511Leaf = String(repeating: "[", count: 511) + "0" + String(repeating: "]", count: 511)
        let atLimitLeaf = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(arrays511Leaf.utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(atLimitLeaf) != nil)
        _ = try decoder.decode(Envelope.self, from: atLimitLeaf)

        // 512 nested arrays inside root `{` = 513 total containers -> rejected by both scanner and JSONDecoder.
        let arrays512Empty = String(repeating: "[", count: 512) + String(repeating: "]", count: 512)
        let overLimitEmpty = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(arrays512Empty.utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(overLimitEmpty) == nil)
        #expect((try? decoder.decode(Envelope.self, from: overLimitEmpty)) == nil)

        let arrays512Leaf = String(repeating: "[", count: 512) + "0" + String(repeating: "]", count: 512)
        let overLimitLeaf = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(arrays512Leaf.utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(overLimitLeaf) == nil)
        #expect((try? decoder.decode(Envelope.self, from: overLimitLeaf)) == nil)

        // Depth limits through `params` (2 open), `_meta` (3 open), and `error` (2 open).
        let arrays510 = String(repeating: "[", count: 510) + "0" + String(repeating: "]", count: 510)
        let arrays511 = String(repeating: "[", count: 511) + "0" + String(repeating: "]", count: 511)
        let arrays509 = String(repeating: "[", count: 509) + "0" + String(repeating: "]", count: 509)

        let paramsAt = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":"#.utf8) + Data(arrays510.utf8) + Data("}}".utf8)
        let paramsOver = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":"#.utf8) + Data(arrays511.utf8) + Data("}}".utf8)
        #expect(TopLevelJSONScanner.scan(paramsAt, inspectParams: true) != nil)
        _ = try decoder.decode(Envelope.self, from: paramsAt)
        #expect(TopLevelJSONScanner.scan(paramsOver, inspectParams: true) == nil)

        let metaAt = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":{"x":"#.utf8) + Data(arrays509.utf8) + Data("}}}".utf8)
        let metaOver = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":{"x":"#.utf8) + Data(arrays510.utf8) + Data("}}}".utf8)
        #expect(TopLevelJSONScanner.scan(metaAt, inspectParams: true) != nil)
        _ = try decoder.decode(Envelope.self, from: metaAt)
        #expect(TopLevelJSONScanner.scan(metaOver, inspectParams: true) == nil)

        let errAt = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"data":"#.utf8) + Data(arrays510.utf8) + Data("}}".utf8)
        let errOver = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"data":"#.utf8) + Data(arrays511.utf8) + Data("}}".utf8)
        #expect(TopLevelJSONScanner.scan(errAt) != nil)
        _ = try decoder.decode(Envelope.self, from: errAt)
        #expect(TopLevelJSONScanner.scan(errOver) == nil)

        // Nested objects (leaf-bearing and empty) and alternating object/array containers at the 512-container boundary.
        let objects511 = String(repeating: #"{"a":"#, count: 511) + "0" + String(repeating: "}", count: 511)
        let objects512 = String(repeating: #"{"a":"#, count: 512) + "0" + String(repeating: "}", count: 512)
        let objAt = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(objects511.utf8) + Data("}".utf8)
        let objOver = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(objects512.utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(objAt) != nil)
        _ = try decoder.decode(Envelope.self, from: objAt)
        #expect(TopLevelJSONScanner.scan(objOver) == nil)
        #expect((try? decoder.decode(Envelope.self, from: objOver)) == nil)

        let objects511Empty = String(repeating: #"{"a":"#, count: 510) + "{}" + String(repeating: "}", count: 510)
        let objects512Empty = String(repeating: #"{"a":"#, count: 511) + "{}" + String(repeating: "}", count: 511)
        let objEmptyAt = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(objects511Empty.utf8) + Data("}".utf8)
        let objEmptyOver = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data(objects512Empty.utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(objEmptyAt) != nil)
        _ = try decoder.decode(Envelope.self, from: objEmptyAt)
        #expect(TopLevelJSONScanner.scan(objEmptyOver) == nil)
        #expect((try? decoder.decode(Envelope.self, from: objEmptyOver)) == nil)

        var altOpen = ""
        var altClose = ""
        for level in 0..<511 {
            if level.isMultiple(of: 2) {
                altOpen.append(#"{"a":"#)
                altClose.append("}")
            } else {
                altOpen.append("[")
                altClose.append("]")
            }
        }
        let altAt = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data((altOpen + "0" + String(altClose.reversed())).utf8) + Data("}".utf8)
        let altOver = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + Data((altOpen + "[0]" + String(altClose.reversed())).utf8) + Data("}".utf8)
        #expect(TopLevelJSONScanner.scan(altAt) != nil)
        _ = try decoder.decode(Envelope.self, from: altAt)
        #expect(TopLevelJSONScanner.scan(altOver) == nil)
        #expect((try? decoder.decode(Envelope.self, from: altOver)) == nil)
    }

    @Test("Iterative skipValue clears ContainerKindStack bits across all 64-bit word boundaries and rejects mismatched delimiters")
    func iterativeSkipValueBitClearingAndDelimiters() throws {
        // Exercise popping a non-empty object and opening a sibling non-empty array at every
        // 64-bit word boundary (clearing previously set bits via `w & ~mask` across w0...w7).
        for prefixDepth in [0, 62, 63, 64, 127, 128, 192, 256, 320, 384, 448, 508] {
            let open = String(repeating: "[", count: prefixDepth)
            let close = String(repeating: "]", count: prefixDepth)
            // Inside `open`, `[` opens a sibling list at level `prefixDepth`; `{"a":1}` sets the bit
            // at `prefixDepth + 1`, pops it, and `[2]` reuses `prefixDepth + 1` as an array.
            let body = #"{"jsonrpc":"2.0","id":1,"result":"# + open + #"[{"a":1},[2],{"b":3},[4]]"# + close + "}"
            #expect(
                TopLevelJSONScanner.scan(Data(body.utf8)) != nil,
                "Expected valid scan after object->array bit clearing at depth \(prefixDepth)")
        }

        // Shallow and deep mismatched closing delimiters and post-comma malformed object syntax.
        let deepFlippedObj =
            #"{"jsonrpc":"2.0","id":1,"result":"#
            + String(repeating: #"{"a":"#, count: 70) + "1" + "]" + String(repeating: "}", count: 69) + "}"
        let deepFlippedArr =
            #"{"jsonrpc":"2.0","id":1,"result":"#
            + String(repeating: "[", count: 70) + "1" + "}" + String(repeating: "]", count: 69) + "}"
        let malformed = [
            #"{"jsonrpc":"2.0","id":1,"result":{"a":1]}"#,
            #"{"jsonrpc":"2.0","id":1,"result":[1}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"a":[1}}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":[{"a":1]]}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"a":1,"b" 2}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"a":1,2:3}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"a":1,"b":}}"#,
            deepFlippedObj,
            deepFlippedArr,
        ]
        for bad in malformed {
            #expect(TopLevelJSONScanner.scan(Data(bad.utf8)) == nil, "Expected nil for malformed payload: \(bad)")
        }
    }

    @Test("TopLevelJSONScanner scan and splice work on Data slices with non-zero startIndex and reject duplicate keys")
    func sliceAndDuplicateKeyCoverage() throws {
        let prefix = Data("PADDING_BYTES_".utf8)
        let payload = Data(
            #"{"jsonrpc":"2.0","id":"req\/1","method":"tools/call","params":{"name":"my\"tool","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                .utf8)
        let wrapped = prefix + payload + Data("_SUFFIX".utf8)
        let slice = wrapped[prefix.count..<(prefix.count + payload.count)]
        #expect(slice.startIndex > 0)

        let scanned = try #require(TopLevelJSONScanner.scan(slice, inspectParams: true))
        #expect(scanned.id == .string("req/1"))
        #expect(scanned.method == "tools/call")
        #expect(scanned.paramsName == #"my"tool"#)
        #expect(scanned.metaProtocolVersion == "2026-07-28")

        let metaRange = try #require(scanned.paramsMetaRange)
        let metaSlice = slice[(slice.startIndex + metaRange.lowerBound)..<(slice.startIndex + metaRange.upperBound)]
        let decodedMeta = try JSONDecoder().decode(Metadata.self, from: metaSlice)
        #expect(decodedMeta.protocolVersion == "2026-07-28")

        let idRange = try #require(scanned.idValueRange)
        let spliced = TopLevelJSONScanner.splice(slice, range: idRange, with: MCPJSON.encodeID(.number(99)))
        let decodedAfter = try JSONDecoder().decode(Value.self, from: spliced)
        #expect(decodedAfter.objectValue?["id"] == .int(99))
        #expect(decodedAfter.objectValue?["method"] == .string("tools/call"))

        // Explicit == nil assertions for duplicate keys at every inspected level.
        let duplicatePayloads = [
            #"{"jsonrpc":"2.0","jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1,"id":2,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"a","method":"b"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{},"result":{}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":1,"code":2}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"a","name":"b"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"a","uri":"b"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tasks/get","params":{"taskId":"a","taskId":"b"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":{"k":1},"_meta":{"k":2}}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"a","io.modelcontextprotocol/protocolVersion":"b"}}}"#,
        ]
        for dup in duplicatePayloads {
            #expect(
                TopLevelJSONScanner.scan(Data(dup.utf8), inspectParams: true) == nil,
                "Expected nil for duplicate key payload: \(dup)")
        }
    }

    @Test("TopLevelJSONScanner inspects params.uri, params.taskId, empty protocolVersion, and non-object params")
    func paramsInspectionEdgeCases() throws {
        let readRes = Data(
            #"{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"file:///a/b","_meta":{"io.modelcontextprotocol/protocolVersion":""}}}"#
                .utf8)
        let s1 = try #require(TopLevelJSONScanner.scan(readRes, inspectParams: true))
        #expect(s1.paramsURI == "file:///a/b")
        #expect(s1.metaProtocolVersion == nil) // empty string treated as nil
        #expect(s1.hasEmptyMetaProtocolVersion)
        #expect(s1.paramsMetaRange != nil)

        // _meta without protocolVersion and with non-string protocolVersion keep hasEmptyMetaProtocolVersion false.
        let metaWithoutVersion = Data(
            #"{"jsonrpc":"2.0","id":11,"method":"ping","params":{"_meta":{"progressToken":"tok-1"}}}"#.utf8)
        let sNoVer = try #require(TopLevelJSONScanner.scan(metaWithoutVersion, inspectParams: true))
        #expect(sNoVer.paramsMetaRange != nil)
        #expect(sNoVer.metaProtocolVersion == nil)
        #expect(!sNoVer.hasEmptyMetaProtocolVersion)

        let metaNonStringVersion = Data(
            #"{"jsonrpc":"2.0","id":12,"method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":123}}}"#
                .utf8)
        let sNonStrVer = try #require(TopLevelJSONScanner.scan(metaNonStringVersion, inspectParams: true))
        #expect(sNonStrVer.paramsMetaRange != nil)
        #expect(sNonStrVer.metaProtocolVersion == nil)
        #expect(!sNonStrVer.hasEmptyMetaProtocolVersion)

        let metaWithVersion = Data(
            #"{"jsonrpc":"2.0","id":13,"method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                .utf8)
        let sWithVer = try #require(TopLevelJSONScanner.scan(metaWithVersion, inspectParams: true))
        #expect(sWithVer.metaProtocolVersion == "2026-07-28")
        #expect(!sWithVer.hasEmptyMetaProtocolVersion)

        let taskReq = Data(
            #"{"jsonrpc":"2.0","id":2,"method":"tasks/get","params":{"taskId":"task-42"}}"#.utf8)
        let s2 = try #require(TopLevelJSONScanner.scan(taskReq, inspectParams: true))
        #expect(s2.paramsTaskID == "task-42")
        #expect(s2.paramsMetaRange == nil)

        // Non-string name / non-object _meta / non-object params / non-object error still scan cleanly.
        let nonString = Data(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":123,"_meta":"nope"}}"#.utf8)
        let s3 = try #require(TopLevelJSONScanner.scan(nonString, inspectParams: true))
        #expect(s3.paramsName == nil)
        #expect(s3.paramsMetaRange == nil)

        let arrayParams = Data(#"{"jsonrpc":"2.0","id":4,"method":"ping","params":[1,2,3]}"#.utf8)
        let s4 = try #require(TopLevelJSONScanner.scan(arrayParams, inspectParams: true))
        #expect(s4.method == "ping")
        #expect(s4.paramsMetaRange == nil)

        let nonObjectError = Data(#"{"jsonrpc":"2.0","id":5,"error":"bad"}"#.utf8)
        let s5 = try #require(TopLevelJSONScanner.scan(nonObjectError))
        #expect(s5.hasError)
        #expect(s5.errorCode == nil)
    }

    // MARK: - Differential Parity Against Foundation (JSONSerialization & JSONDecoder)

    @Test("Differential oracle: every non-nil TopLevelJSONScanner result matches JSONSerialization and JSONRPCMessageKind")
    func differentialParityAgainstFoundation() throws {
        let corpus: [String] = [
            // Clean requests
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":"abc","method":"tools/call","params":{"name":"search","arguments":{"q":"a\"b\\c\n\t\r\b\f\/","n":-12.5e+2,"ok":true,"nil":null,"arr":[1,0,-0,1E-5,{},[]]}}}"#,
            #"{"jsonrpc":"2.0","id":0,"method":"resources/read","params":{"uri":"https://example.com/r","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","progressToken":"p-1"}}}"#,
            #"{"jsonrpc":"2.0","id":"with/slash","method":"tasks/cancel","params":{"taskId":"t-9","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#,
            // Clean notifications
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":1,"progress":50,"total":100}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"r-1","reason":"done"}}"#,
            // Clean responses (success & error)
            #"{"jsonrpc":"2.0","id":1,"result":{}}"#,
            #"{"jsonrpc":"2.0","id":"r1","result":{"content":[{"type":"text","text":"hello \uD83D\uDE00 world"}]}}"#,
            #"{"jsonrpc":"2.0","id":42,"error":{"code":-32601,"message":"Method not found","data":{"detail":"x"}}}"#,
            #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#,
            // Quirky but valid JSON (non-2.0 jsonrpc, mixed fields, empty object, whitespace)
            #"  { "jsonrpc" : "1.0" , "id" : 7 , "method" : "ping" }  "#,
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"jsonrpc":2,"id":1,"result":{}}"#,
            #"{"jsonrpc":"2.0","id":null,"method":"ping","error":{"code":-32600,"message":"bad"}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-32603,"message":"both"}}"#,
            #"{}"#,
            // Ambiguous / malformed (must return nil or match Foundation if non-nil)
            #"{"jsonrpc":"2.0","id":1,"method":"ping","method":"pong"}"#,
            #"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"\uD800"}"#,
            #"{"jsonrpc":"\1,"id":1,"result":{}}"#,
            #"{"jsonrpc":"2.0","id":1,"params":{"x":20e307}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":1e-324}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":1e-1000}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":1e+0001}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":1e-0001}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":100000000000000000e-129}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":100000000000000000e128}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":1\#(String(repeating: "0", count: 165))}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":0.\#(String(repeating: "0", count: 128))1}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":0.\#(String(repeating: "0", count: 127))1e-1}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":9999999999999999999.999999999999999999e100}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":9999999999999999999.999999999999999999e-100}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"n":01}}"#,
        ]

        let decoder = JSONDecoder()

        for text in corpus {
            let data = Data(text.utf8)
            guard let scanned = TopLevelJSONScanner.scan(data, inspectParams: true) else {
                continue
            }

            // Invariant 1: Foundation's JSONSerialization AND JSONDecoder (Value) MUST accept
            // any payload the scanner accepts.
            let objAny = try JSONSerialization.jsonObject(with: data)
            let obj = try #require(objAny as? [String: Any], "Expected JSON object for: \(text)")
            _ = try decoder.decode(Value.self, from: data)

            // Invariant 2: jsonrpc version check matches Foundation.
            let expectedIs20 = (obj["jsonrpc"] as? String) == "2.0"
            #expect(scanned.jsonrpcIs2_0 == expectedIs20, "jsonrpc mismatch for: \(text)")

            // Invariant 3: id matches Foundation & JSONRPCMessageKind.
            #expect(scanned.hasID == (obj["id"] != nil), "hasID mismatch for: \(text)")
            if obj["id"] is NSNull {
                #expect(scanned.idIsNull && scanned.id == nil)
            } else if let s = obj["id"] as? String {
                #expect(scanned.id == .string(s))
            } else if let n = obj["id"] as? Int {
                #expect(scanned.id == .number(n))
            }

            // Invariant 4: method, result, error, errorCode match Foundation.
            #expect(scanned.hasMethod == (obj["method"] != nil))
            #expect(scanned.method == (obj["method"] as? String))
            #expect(scanned.hasResult == (obj["result"] != nil))
            #expect(scanned.hasError == (obj["error"] != nil))
            let expectedErrorCode = (obj["error"] as? [String: Any])?["code"] as? Int
            #expect(scanned.errorCode == expectedErrorCode)

            // Invariant 5: resultValueRange decodes to the exact same Value as the full object's "result".
            if let resultRange = scanned.resultValueRange {
                let sliceValue = try decoder.decode(Value.self, from: data[resultRange])
                let fullValue = try decoder.decode(Value.self, from: data)
                #expect(sliceValue == fullValue.objectValue?["result"])
            }

            // Invariant 6: paramsMetaRange decodes to the exact same Metadata as params._meta.
            if let metaRange = scanned.paramsMetaRange {
                let sliceMeta = try decoder.decode(Metadata.self, from: data[metaRange])
                let fullValue = try decoder.decode(Value.self, from: data)
                let expectedMetaValue = fullValue.objectValue?["params"]?.objectValue?["_meta"]
                #expect(try Value(encoding: sliceMeta) == expectedMetaValue)
            }

            // Invariant 7: idValueRange splice rewrites ONLY "id" and preserves all other members.
            if let idRange = scanned.idValueRange {
                let replacement = ID.string("rewritten-\(text.count)")
                let spliced = TopLevelJSONScanner.splice(data, range: idRange, with: MCPJSON.encodeID(replacement))
                let beforeVal = try decoder.decode(Value.self, from: data)
                let afterVal = try decoder.decode(Value.self, from: spliced)
                var expectedDict = try #require(beforeVal.objectValue)
                expectedDict["id"] = .string("rewritten-\(text.count)")
                #expect(afterVal == .object(expectedDict))
            }

            // Invariant 8: JSONRPCMessageKind agrees on valid 2.0 requests, notifications, and responses.
            if scanned.jsonrpcIs2_0 {
                let kind = try decoder.decode(JSONRPCMessageKind.self, from: data)
                if let id = scanned.id, let method = scanned.method, !scanned.hasResult, !scanned.hasError {
                    if case .request(let kindID, let kindMethod) = kind {
                        #expect(kindID == id)
                        #expect(kindMethod == method)
                    } else {
                        Issue.record("Expected .request for: \(text)")
                    }
                } else if !scanned.hasID, let method = scanned.method, !scanned.hasResult, !scanned.hasError {
                    if case .notification(let kindMethod) = kind {
                        #expect(kindMethod == method)
                    } else {
                        Issue.record("Expected .notification for: \(text)")
                    }
                } else if !scanned.hasMethod, scanned.hasResult != scanned.hasError,
                    let id = scanned.id
                {
                    if case .response(let kindID) = kind {
                        #expect(kindID == id)
                    } else {
                        Issue.record("Expected .response for: \(text)")
                    }
                }
            }
        }
    }

    @Test("Scanner falls back to Foundation for numbers near IEEE 754 / NSDecimal limits")
    func testRejectsFoundationIncompatibleNumbers() {
        let fallbackNumbers = [
            "1e-324",
            "1e-1000",
            "1e-101",
            "1e101",
            "1e+0001",
            "1e-0001",
            "1e400",
            "20e307",
            "100000000000000000e-129",
            "100000000000000000e128",
            "1" + String(repeating: "0", count: 19), // 20 integer digits
            "0." + String(repeating: "0", count: 18) + "1", // 19 fractional digits
            "0." + String(repeating: "0", count: 127) + "1e-1",
            "0.1e-307",
        ]
        for num in fallbackNumbers {
            let payload = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"n":\#(num)}}"#.utf8)
            #expect(
                TopLevelJSONScanner.scan(payload, inspectParams: true) == nil,
                "Expected scanner fallback for number: \(num)")
        }

        let fastPathNumbers = [
            "0", "-0.0", "42", "-1234567890", "9223372036854775807",
            "3.141592653589793", "1e-5", "1e-100", "1e100",
            "9999999999999999999", // 19 integer digits
            "0." + String(repeating: "9", count: 18), // 18 fractional digits
            "9999999999999999999." + String(repeating: "9", count: 18) + "e100",
            "9999999999999999999." + String(repeating: "9", count: 18) + "e-100",
        ]
        for num in fastPathNumbers {
            let payload = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"n":\#(num)}}"#.utf8)
            #expect(
                TopLevelJSONScanner.scan(payload, inspectParams: true) != nil,
                "Expected scanner fast path for normal number: \(num)")
        }
    }

    @Test("MCPJSON.nestingDepthExceeds handles boundaries, string escapes, EOF backslash, unbalanced delimiters, and slices")
    func nestingDepthExceedsEdgeCases() {
        // Exact boundary for objects, arrays, and mixed containers.
        #expect(!MCPJSON.nestingDepthExceeds(Data("{\"a\":[{\"b\":1}]}".utf8), limit: 3))
        #expect(MCPJSON.nestingDepthExceeds(Data("{\"a\":[{\"b\":1}]}".utf8), limit: 2))

        // limit == 0: empty and scalar data do not exceed; any container does.
        #expect(!MCPJSON.nestingDepthExceeds(Data(), limit: 0))
        #expect(!MCPJSON.nestingDepthExceeds(Data("42".utf8), limit: 0))
        #expect(!MCPJSON.nestingDepthExceeds(Data("\"{{{[[[\"".utf8), limit: 0))
        #expect(MCPJSON.nestingDepthExceeds(Data("{}".utf8), limit: 0))
        #expect(MCPJSON.nestingDepthExceeds(Data("[]".utf8), limit: 0))

        // Escaped quotes (`\"`) keep delimiters inside the string, while escaped backslashes (`\\"`) close the string.
        #expect(!MCPJSON.nestingDepthExceeds(Data(#"{"a":"\"{{{"}"#.utf8), limit: 1))
        #expect(MCPJSON.nestingDepthExceeds(Data(#"{"a":"\\"{{"}"#.utf8), limit: 2))
        #expect(!MCPJSON.nestingDepthExceeds(Data(#"{"a":"\\"{{"}"#.utf8), limit: 3))

        // Trailing backslash at EOF inside an unterminated string must not overrun the buffer.
        #expect(!MCPJSON.nestingDepthExceeds(Data("{\"a\":\"\\".utf8), limit: 1))
        #expect(MCPJSON.nestingDepthExceeds(Data("{\"a\":\"\\".utf8), limit: 0))

        // Unbalanced closing delimiters clamp depth at 0 so subsequent opens cannot underflow past the limit.
        #expect(MCPJSON.nestingDepthExceeds(Data("}}}{{{".utf8), limit: 2))
        #expect(!MCPJSON.nestingDepthExceeds(Data("}}}{{{".utf8), limit: 3))

        // Non-zero Data slice startIndex inspects only the slice bytes, ignoring surrounding delimiters.
        let prefix = Data("{{{{{".utf8)
        let inner = Data("{\"a\":{\"b\":1}}".utf8)
        let suffix = Data("{{{{{".utf8)
        let full = prefix + inner + suffix
        let slice = full[prefix.count..<(prefix.count + inner.count)]
        #expect(slice.startIndex > 0)
        #expect(!MCPJSON.nestingDepthExceeds(slice, limit: 2))
        #expect(MCPJSON.nestingDepthExceeds(slice, limit: 1))
    }
}
