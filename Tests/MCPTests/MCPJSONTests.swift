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

    // MARK: - Zero-Throw Value Parser Differential Parity

    @Test("MCPJSON.parseValue matches JSONDecoder across primitives, escapes, numbers, Unicode, and containers")
    func parseValueDifferentialParity() throws {
        let validInputs: [String] = [
            "null",
            "true",
            "false",
            "0",
            "-0",
            "0.0",
            "-0.0",
            "1.0",
            "42.000",
            "-42.00",
            "1e2",
            "1.5e2",
            "-0e0",
            "1.000000000000000001",
            "0.25",
            "-0.125",
            "3.141592653589793",
            "1e-1",
            "1e-5",
            "1e15",
            "1e19",
            "1e-323",
            "9007199254740991.4",
            "9223372036854775807", // Int.max
            "-9223372036854775808", // Int.min
            "9223372036854775808", // Int.max + 1 -> Double
            "-9223372036854775809", // Int.min - 1 -> Double
            "9007199254740991.0", // 2^53 - 1 exact whole decimal
            "9223372036854775808.0",
            "12345678901234567890.0",
            #""""#,
            #""hello""#,
            #""path/with/slashes""#,
            #""a\\""#,
            #""a\\\"b""#,
            #""escaped \" \\ \/ \b \f \n \r \t end""#,
            #""\u0000\u001F\u0041\u00E9\u20AC\uFFFF""#,
            #""surrogate \uD83D\uDE80 \uD800\uDC00 \uDBFF\uDFFF rocket""#,
            #""café 日本語 🚀""#,
            "[]",
            "{}",
            "[null,true,false,0,-1,0.5,\"str\",[],{}]",
            #"{"a":1,"b":"two","c":[true,false,null],"d":{"nested":"ok"}}"#,
            // Escaped keys in Value objects
            #"{"\u0061":"x","a\"b\\c":"y","\uD83D\uDE80":"rocket"}"#,
            " \t\r\n { \n \"x\" : [ 1 , 2 , 3 ] } \r\n ",
        ]

        let foundationDecoder = JSONDecoder()
        let strictDecoder = MCPJSON.makeDecoder()

        for json in validInputs {
            let data = Data(json.utf8)
            let expected = try foundationDecoder.decode(Value.self, from: data)
            let parsed = try #require(MCPJSON.parseValue(data), "Expected fast parseValue for: \(json)")
            #expect(parsed == expected, "Mismatch for: \(json)")
            // Also verify strictJSONKey Value.init(from:) matches plain JSONDecoder identically.
            let strictDecoded = try strictDecoder.decode(Value.self, from: data)
            #expect(strictDecoded == expected, "Strict decoder mismatch for: \(json)")

            // Verify non-zero startIndex Data slices.
            let padded = Data("XXXX".utf8) + data + Data("YYYY".utf8)
            let slice = padded[4..<(4 + data.count)]
            #expect(MCPJSON.parseValue(slice) == expected, "Slice mismatch for: \(json)")
        }
    }

    @Test("MCPJSON.parseValue enforces Value.maximumCodingDepth and rejects malformed or fallback inputs")
    func parseValueRejectsMalformedAndEnforcesDepth() throws {
        // Default depth bound matches Value.maximumCodingDepth (80): 80 passes and matches
        // both plain JSONDecoder and strict MCPJSON.makeDecoder(); 81 returns nil on the fast
        // path and throws DecodingError.dataCorrupted on both decoders.
        let maxDepth = Value.maximumCodingDepth
        let plainDecoder = JSONDecoder()
        let strictContainerDecoder = MCPJSON.makeDecoder()

        let depthMaxArr = Data((String(repeating: "[", count: maxDepth) + String(repeating: "]", count: maxDepth)).utf8)
        let depthOverArr = Data(
            (String(repeating: "[", count: maxDepth + 1) + String(repeating: "]", count: maxDepth + 1)).utf8)
        let expectedMaxArr = try plainDecoder.decode(Value.self, from: depthMaxArr)
        #expect(MCPJSON.parseValue(depthMaxArr) == expectedMaxArr)
        #expect((try strictContainerDecoder.decode(Value.self, from: depthMaxArr)) == expectedMaxArr)
        #expect(MCPJSON.parseValue(depthOverArr) == nil)
        expectDataCorrupted { _ = try plainDecoder.decode(Value.self, from: depthOverArr) }
        expectDataCorrupted { _ = try strictContainerDecoder.decode(Value.self, from: depthOverArr) }

        let depthMaxObj = Data(
            (String(repeating: #"{"a":"#, count: maxDepth) + "1" + String(repeating: "}", count: maxDepth)).utf8)
        let depthOverObj = Data(
            (String(repeating: #"{"a":"#, count: maxDepth + 1) + "1" + String(repeating: "}", count: maxDepth + 1)).utf8)
        let expectedMaxObj = try plainDecoder.decode(Value.self, from: depthMaxObj)
        #expect(MCPJSON.parseValue(depthMaxObj) == expectedMaxObj)
        #expect((try strictContainerDecoder.decode(Value.self, from: depthMaxObj)) == expectedMaxObj)
        #expect(MCPJSON.parseValue(depthOverObj) == nil)
        expectDataCorrupted { _ = try plainDecoder.decode(Value.self, from: depthOverObj) }
        expectDataCorrupted { _ = try strictContainerDecoder.decode(Value.self, from: depthOverObj) }

        // Explicit higher maximumDepth (512) also runs iteratively in O(1) OS stack.
        let depth512 = Data((String(repeating: "[", count: 512) + String(repeating: "]", count: 512)).utf8)
        let depth513 = Data((String(repeating: "[", count: 513) + String(repeating: "]", count: 513)).utf8)
        var arrCursor = try #require(MCPJSON.parseValue(depth512, maximumDepth: 512))
        var arrDepth = 0
        while case .array(let items) = arrCursor {
            arrDepth += 1
            if let first = items.first {
                arrCursor = first
            } else {
                break
            }
        }
        #expect(arrDepth == 512)
        #expect(MCPJSON.parseValue(depth513, maximumDepth: 512) == nil)

        let rejectedOrFallback: [String] = [
            "",
            "   \t\r\n  ",
            "{",
            "[1,2,]",
            #"{"a":1,}"#,
            "01",
            "-01",
            "+1",
            ".5",
            "1.",
            "1e",
            "1e+",
            "-",
            "tru",
            "fals",
            "nul",
            "NaN",
            "Infinity",
            "1e309",
            "1e-324", // subnormal underflow -> fallback
            "1e18", // exponent in [2^53, 2^63] -> fallback
            "9007199254740993e0", // >53-bit exponent literal -> fallback
            "1.00000000000001e17", // <=15 digits in [2^53, 2^63] -> fallback (no Double rounding corruption)
            "9.22337203685e18", // <=15 digits in [2^53, 2^63] -> fallback
            "1000000000001e6", // <=15 digits in [2^53, 2^63] -> fallback
            "9007199254740993.0", // whole-number decimal >= 2^53 -> fallback for cross-Foundation parity
            "9223372036854775296.0", // whole-number decimal near Int.max -> fallback
            "9223372036854775807.0", // Int.max.0 -> fallback
            "-9223372036854775808.0", // Int.min.0 -> fallback
            "-9223372036854775809.0", // overflowed negative whole decimal rounding to -2^63 -> fallback
            "9007199254740991.5", // rounds to 2^53 in Double -> fallback to Foundation (.double)
            "-9007199254740991.5", // rounds to -2^53 in Double -> fallback to Foundation (.double)
            "9007199254740992.4", // fractional in [2^53, 2^63] -> fallback to Foundation (.double)
            "9007199254740993.5", // fractional in [2^53, 2^63] -> fallback to Foundation (.double)
            "-9223372036854775809.5", // rounds to Int.min in Double -> fallback to Foundation (.double)
            #"{"k":1,"k":2,"k":"last"}"#, // duplicate keys -> fallback to Foundation
            #"{"a":1} trailing"#,
            "\"", // trailing quote at EOF (empty remainder before memchr)
            "{\"", // trailing quote at EOF inside object key (empty remainder before memchr)
            #""unterminated"#,
            #""a\""#,
            #""\x20""#,
            #""\a""#,
            #""\u123G""#,
            #""\u12""#,
            #""\uD800""#,
            #""\uDBFF""#,
            #""\uDC00""#,
            #""\uDFFF""#,
            #""\uD800\u0041""#,
            #""\uD800\uD800""#,
            #""\uD800\uDC0""#,
            #""\uD800\n""#,
        ]
        for json in rejectedOrFallback {
            #expect(MCPJSON.parseValue(Data(json.utf8)) == nil, "Expected nil for: \(json)")
        }

        // Verify fallback numbers in [2^53, 2^63] still match Foundation identically through MCPJSON.makeDecoder().
        let precisionFallbackCases = [
            "1e18", "1.00000000000001e17", "9.22337203685e18", "1000000000001e6",
            "9007199254740993.0", "9223372036854775296.0", "9223372036854775807.0",
            "-9223372036854775808.0", "-9223372036854775809.0",
            "9007199254740991.5", "-9007199254740991.5", "9007199254740992.4",
            "9007199254740993.5", "-9223372036854775809.5",
        ]
        let strictDecoder = MCPJSON.makeDecoder()
        let foundationDecoder = JSONDecoder()
        for json in precisionFallbackCases {
            let data = Data(json.utf8)
            #expect(MCPJSON.parseValue(data) == nil)
            let expected = try foundationDecoder.decode(Value.self, from: data)
            let actual = try strictDecoder.decode(Value.self, from: data)
            #expect(actual == expected, "Fallback mismatch for: \(json)")
        }

        // UTF-8 BOM falls back cleanly.
        let bomPayload = Data([0xEF, 0xBB, 0xBF]) + Data(#"{"ok":true}"#.utf8)
        #expect(MCPJSON.parseValue(bomPayload) == nil)

        // Every unescaped control byte 0x00...0x1F rejected across SWAR offsets (plain and escaped strings).
        for control in UInt8(0x00)...UInt8(0x1F) {
            for prefixLen in [0, 3, 7, 8, 15] {
                var raw = Data("\"".utf8)
                raw.append(Data(repeating: UInt8(ascii: "a"), count: prefixLen))
                raw.append(control)
                raw.append(Data("z\"".utf8))
                #expect(MCPJSON.parseValue(raw) == nil)
            }
            // Control byte before and after an escape in `parseEscapedString`.
            var beforeEsc = Data("\"".utf8)
            beforeEsc.append(control)
            beforeEsc.append(Data("\\n\"".utf8))
            #expect(MCPJSON.parseValue(beforeEsc) == nil)

            var afterEsc = Data("\"\\n".utf8)
            afterEsc.append(control)
            afterEsc.append(Data("z\"".utf8))
            #expect(MCPJSON.parseValue(afterEsc) == nil)
        }

        // Invalid UTF-8 byte sequences rejected (plain and inside escaped strings).
        let invalidUTF8: [[UInt8]] = [
            [0x22, 0x80, 0x22],
            [0x22, 0xC0, 0xAF, 0x22],
            [0x22, 0xC1, 0xBF, 0x22],
            [0x22, 0xE0, 0x9F, 0x80, 0x22],
            [0x22, 0xED, 0xA0, 0x80, 0x22],
            [0x22, 0xF0, 0x8F, 0xBF, 0xBF, 0x22],
            [0x22, 0xF4, 0x90, 0x80, 0x80, 0x22],
        ]
        for bytes in invalidUTF8 {
            #expect(MCPJSON.parseValue(Data(bytes)) == nil)
            // Same invalid payload after `\n` inside `parseEscapedString`.
            var escapedBytes: [UInt8] = [0x22, 0x5C, 0x6E]
            escapedBytes.append(contentsOf: bytes.dropFirst())
            #expect(MCPJSON.parseValue(Data(escapedBytes)) == nil)
        }
    }

    @Test("MCPJSON.parseCallToolResult and parseCallToolRequest match JSONDecoder across fast and fallback shapes")
    func parseCallToolFastPathsParity() throws {
        let decoder = MCPJSON.makeDecoder()
        let foundationDecoder = JSONDecoder()

        let resultSamples: [String] = [
            #"{"content":[]}"#,
            #"{"content":[{"type":"text","text":"hello \"world\"\n"}]}"#,
            #"{"content":[{"type":"text","text":"ok","annotations":null,"_meta":{"k":"v"}}],"isError":true,"resultType":"complete","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"s","version":"1"}}}"#,
            // Annotated text blocks in both key orders (`text` before `annotations` and vice versa).
            #"{"content":[{"type":"text","text":"important","annotations":{"audience":["user"],"priority":0.8,"lastModified":"2026-01-01T00:00:00Z"}}]}"#,
            #"{"content":[{"annotations":{"audience":["assistant"],"priority":0.5},"text":"ordered","type":"text"}]}"#,
            #"{"content":[{"type":"text","text":"summary"}],"structuredContent":{"items":[{"id":1,"score":0.25},{"id":2,"score":1.0}],"flag":true},"isError":false}"#,
            #"{"content":[{"type":"text","text":"x"}],"structuredContent":null,"isError":null,"_meta":null,"resultType":null}"#,
            #"{"content":[{"type":"image","data":"aGk=","mimeType":"image/png"}],"structuredContent":{"ok":true}}"#,
            #"{"content":[{"type":"audio","data":"aGk=","mimeType":"audio/wav"}]}"#,
            #"{"content":[{"type":"resource","resource":{"uri":"file:///a.txt","mimeType":"text/plain","text":"hello"}}]}"#,
            #"{"content":[{"type":"resource","resource":{"uri":"file:///b.bin","mimeType":"application/octet-stream","blob":"aGk="}}]}"#,
            #"{"content":[{"type":"resource_link","uri":"file:///c.txt","name":"c.txt"}]}"#,
            // Mixed array: plain text + sorted-key image (`"data"` before `"type"`) + annotated text.
            #"{"content":[{"type":"text","text":"before"},{"data":"aGk=","mimeType":"image/png","type":"image"},{"type":"text","text":"after","annotations":{"priority":0.9}}]}"#,
            // Unknown top-level keys outside CallTool.Result.CodingKeys (before/after content, or duplicated)
            // are skipped on the fast path without discarding parsed content.
            #"{"content":[{"type":"text","text":"x"}],"extraUnknown":[1,2,3]}"#,
            #"{"leadingExtra":{"nested":[true,null]},"content":[{"type":"text","text":"x"}]}"#,
            #"{"dupExtra":1,"content":[{"type":"text","text":"x"}],"dupExtra":"two"}"#,
            // Unknown content block type and content blocks carrying extra keys fall back per-element.
            #"{"content":[{"type":"future_content","payload":{"k":1,"flag":true}}]}"#,
            #"{"content":[{"type":"text","text":"with-extra","extraKey":42}]}"#,
            #"{"content":[{"type":"image","data":"aGk=","mimeType":"image/png","extraKey":true}]}"#,
        ]
        for json in resultSamples {
            let data = Data(json.utf8)
            let expected = try foundationDecoder.decode(CallTool.Result.self, from: data)
            let parsed = try #require(
                MCPJSON.parseCallToolResult(data, using: decoder), "Expected fast CallTool.Result for: \(json)")
            #expect(parsed == expected, "Mismatch for: \(json)")

            let padded = Data("ZZZ".utf8) + data
            #expect(MCPJSON.parseCallToolResult(padded[3...], using: decoder) == expected)
        }

        let resultFallbacks: [String] = [
            #"{}"#, // missing content
            #"{"content":[{"type":"text","text":"x"}],"resultType":"input_required","inputRequests":{},"requestState":"s"}"#,
            #"{"resultType":"task","taskId":"t1","status":"working","createdAt":"2026-01-01T00:00:00Z","lastUpdatedAt":"2026-01-01T00:00:00Z","ttlMs":null}"#,
            #"{"task":{"taskId":"t1","status":"working","createdAt":"2026-01-01T00:00:00Z","lastUpdatedAt":"2026-01-01T00:00:00Z","ttl":null}}"#,
            #"{"content":[],"resultType":"future_type"}"#,
            #"{"content":[],"content":[]}"#,
            #"{"\u0063ontent":[]}"#,
            #"{"content":[],"isError":"yes"}"#,
            #"{"content":[],"badExtra":[1,]}"#, // malformed unknown value -> fallback
            #"{"content":[]} trailing"#,
        ]
        for json in resultFallbacks {
            #expect(MCPJSON.parseCallToolResult(Data(json.utf8), using: decoder) == nil, "Expected nil for: \(json)")
        }

        let requestSamples: [String] = [
            #"{"jsonrpc":"2.0","id":0,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":9223372036854775807,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":-9223372036854775808,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":"req-1","method":"tools/call","params":{"name":"echo","arguments":{"msg":"hi","n":42,"f":0.5},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#,
            #"{"jsonrpc":"2.0","id":-5,"method":"tools/call","params":{"name":"echo","arguments":null,"_meta":null,"requestState":null,"task":null}}"#,
            // Unknown parameter keys outside CallTool.Parameters.CodingKeys (before/after name, or duplicated)
            // are skipped on the fast path.
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","extra":[1,2,3]}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"leadingExtra":{"k":"v"},"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"dupExtra":1,"name":"echo","dupExtra":2}}"#,
        ]
        for json in requestSamples {
            let data = Data(json.utf8)
            let expected = try foundationDecoder.decode(Request<CallTool>.self, from: data)
            let parsed = try #require(
                MCPJSON.parseCallToolRequest(data), "Expected fast CallTool request for: \(json)")
            #expect(parsed == expected, "Mismatch for: \(json)")

            let padded = Data("QQ".utf8) + data
            #expect(MCPJSON.parseCallToolRequest(padded[2...]) == expected)
        }

        let requestFallbacks: [String] = [
            #"{"jsonrpc":"2.0","id":null,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"1.0","id":1,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":01,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":1.0,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":1e2,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":9223372036854775808,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":[1,2]}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","_meta":"bad"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","badExtra":[1,]}}"#, // malformed unknown value -> fallback
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo"}} trailing"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","inputResponses":null}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","requestState":"sealed"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","task":{}}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"a","name":"b"}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"\u006eame":"echo"}}"#,
        ]
        for json in requestFallbacks {
            #expect(MCPJSON.parseCallToolRequest(Data(json.utf8)) == nil, "Expected nil for: \(json)")
        }

        // Depth boundaries at 511, 512, and 513 for skipValue paths, and at Value.maximumCodingDepth
        // (80) for every Value-bearing path compared directly against full-envelope JSONDecoder.
        func nestedArrays(_ depth: Int) -> String {
            String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        }

        // parseCallToolResult: unknown top-level key and content fallback element skipValue bounds.
        for (totalDepth, expectFast) in [(511, true), (512, true), (513, false)] {
            let topSkipInner = nestedArrays(totalDepth - 1)
            let topSkipPayload = Data(#"{"content":[],"extraSkip":\#(topSkipInner)}"#.utf8)
            #expect(
                (MCPJSON.parseCallToolResult(topSkipPayload, using: decoder) != nil) == expectFast,
                "Unexpected parseCallToolResult unknown-key result at total depth \(totalDepth)")

            let blockInner = nestedArrays(totalDepth - 3)
            let payload = Data(
                #"{"content":[{"type":"image","data":"aGk=","mimeType":"image/png","skip":\#(blockInner)}]}"#.utf8)
            #expect(
                (MCPJSON.parseCallToolResult(payload, using: decoder) != nil) == expectFast,
                "Unexpected parseCallToolResult image-skip result at total depth \(totalDepth)")
        }

        // Full-envelope JSON-RPC response helper for verifying exact Value.maximumCodingDepth parity
        // across `parseCallToolResult(..., enclosingDepth: 1)`, production
        // `decodeResponseResult(fromResultData:as: CallTool.Result.self)` (which wires
        // `enclosingDepth: 1` in `Tools.swift`), and full-envelope `JSONDecoder` / `MCPJSON.makeDecoder()`.
        func verifyCallToolResultDepthBound(
            label: String,
            resultJSON: (Int) -> String,
            limit: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            let atLimitResult = Data(resultJSON(limit).utf8)
            let overLimitResult = Data(resultJSON(limit + 1).utf8)
            let atLimitEnvelope = Data(#"{"jsonrpc":"2.0","id":1,"result":\#(resultJSON(limit))}"#.utf8)
            let overLimitEnvelope = Data(#"{"jsonrpc":"2.0","id":1,"result":\#(resultJSON(limit + 1))}"#.utf8)

            let expectedResponse = try foundationDecoder.decode(Response<CallTool>.self, from: atLimitEnvelope)
            guard case .success(let expectedResult) = expectedResponse.result else {
                Issue.record("Expected success response for \(label)", sourceLocation: sourceLocation)
                return
            }
            let fastParsed = try #require(
                MCPJSON.parseCallToolResult(atLimitResult, using: decoder, enclosingDepth: 1),
                "Expected fast path to accept \(label) at limit \(limit)",
                sourceLocation: sourceLocation)
            #expect(fastParsed == expectedResult, "Value mismatch for \(label) at limit \(limit)", sourceLocation: sourceLocation)
            let productionDecoded = try decodeResponseResult(
                fromResultData: atLimitResult, as: CallTool.Result.self, using: decoder)
            #expect(
                productionDecoded == expectedResult,
                "Production decodeResponseResult mismatch for \(label) at limit \(limit)",
                sourceLocation: sourceLocation)
            let strictResponse = try decoder.decode(Response<CallTool>.self, from: atLimitEnvelope)
            #expect(strictResponse == expectedResponse, "Strict decoder mismatch for \(label)", sourceLocation: sourceLocation)

            #expect(
                MCPJSON.parseCallToolResult(overLimitResult, using: decoder, enclosingDepth: 1) == nil,
                "Expected fast path nil for \(label) at limit+1",
                sourceLocation: sourceLocation)
            expectDataCorrupted(
                {
                    do {
                        _ = try decodeResponseResult(
                            fromResultData: overLimitResult, as: CallTool.Result.self, using: decoder)
                    } catch let wrapped as ResultDecodingError {
                        throw wrapped.underlyingError
                    }
                },
                sourceLocation: sourceLocation)
            expectDataCorrupted(
                { _ = try foundationDecoder.decode(Response<CallTool>.self, from: overLimitEnvelope) },
                sourceLocation: sourceLocation)
            expectDataCorrupted(
                { _ = try decoder.decode(Response<CallTool>.self, from: overLimitEnvelope) },
                sourceLocation: sourceLocation)
        }

        let maxDepth = Value.maximumCodingDepth
        try verifyCallToolResultDepthBound(
            label: "structuredContent",
            resultJSON: { n in #"{"content":[],"structuredContent":\#(nestedArrays(n))}"# },
            limit: maxDepth - 2)
        try verifyCallToolResultDepthBound(
            label: "result._meta",
            resultJSON: { n in #"{"content":[],"_meta":{"k":\#(nestedArrays(n))}}"# },
            limit: maxDepth - 3)
        try verifyCallToolResultDepthBound(
            label: "text block _meta",
            resultJSON: { n in #"{"content":[{"type":"text","text":"x","_meta":{"k":\#(nestedArrays(n))}}]}"# },
            limit: maxDepth - 5)
        try verifyCallToolResultDepthBound(
            label: "image block _meta",
            resultJSON: { n in
                #"{"content":[{"type":"image","data":"aGk=","mimeType":"image/png","_meta":{"k":\#(nestedArrays(n))}}]}"#
            },
            limit: maxDepth - 5)
        try verifyCallToolResultDepthBound(
            label: "unknown content block",
            resultJSON: { n in #"{"content":[{"type":"future_block","nested":\#(nestedArrays(n))}]}"# },
            limit: maxDepth - 4)

        // parseCallToolRequest: envelope and params unknown-key skipValue bounds.
        for (totalDepth, expectFast) in [(511, true), (512, true), (513, false)] {
            let envInner = nestedArrays(totalDepth - 1)
            let envPayload = Data(
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo"},"skip":\#(envInner)}"#.utf8)
            #expect(
                (MCPJSON.parseCallToolRequest(envPayload) != nil) == expectFast,
                "Unexpected parseCallToolRequest envelope-skip result at total depth \(totalDepth)")

            let paramInner = nestedArrays(totalDepth - 2)
            let paramPayload = Data(
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","extra":\#(paramInner)}}"#.utf8)
            #expect(
                (MCPJSON.parseCallToolRequest(paramPayload) != nil) == expectFast,
                "Unexpected parseCallToolRequest param-skip result at total depth \(totalDepth)")
        }

        // parseCallToolRequest: arguments and _meta both enforce Value.maximumCodingDepth
        // (root + params + arguments/_meta = 3), matching JSONDecoder and MCPJSON.makeDecoder().
        for (label, makeRequest) in [
            (
                "params.arguments",
                { (n: Int) in
                    #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"x":\#(nestedArrays(n))}}}"#
                }
            ),
            (
                "params._meta",
                { (n: Int) in
                    #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","_meta":{"x":\#(nestedArrays(n))}}}"#
                }
            ),
        ] {
            let atLimit = Data(makeRequest(maxDepth - 3).utf8)
            let overLimit = Data(makeRequest(maxDepth - 2).utf8)
            let expected = try foundationDecoder.decode(Request<CallTool>.self, from: atLimit)
            let parsed = try #require(MCPJSON.parseCallToolRequest(atLimit), "Expected fast \(label) at limit")
            #expect(parsed == expected, "Mismatch for \(label) at limit")
            #expect((try decoder.decode(Request<CallTool>.self, from: atLimit)) == expected)

            #expect(MCPJSON.parseCallToolRequest(overLimit) == nil, "Expected nil for \(label) at limit+1")
            expectDataCorrupted { _ = try foundationDecoder.decode(Request<CallTool>.self, from: overLimit) }
            expectDataCorrupted { _ = try decoder.decode(Request<CallTool>.self, from: overLimit) }
        }
    }

    @Test("MCPJSON.extractTaskID reads v2 and v1 taskIds while skipping large payloads")
    func extractTaskIDParity() throws {
        let largePad = String(repeating: "A", count: 16_384)
        let v2Data = Data(#"{"taskId":"t-v2","status":"working"}"#.utf8)
        #expect(MCPJSON.extractTaskID(from: v2Data) == .some("t-v2"))
        let padded = Data("PP".utf8) + v2Data + Data("QQ".utf8)
        #expect(MCPJSON.extractTaskID(from: padded[2..<(2 + v2Data.count)]) == .some("t-v2"))
        #expect(
            MCPJSON.extractTaskID(from: Data(#"{"task":{"taskId":"t-v1","status":"working"}}"#.utf8)) == .some("t-v1"))
        #expect(
            MCPJSON.extractTaskID(from: Data(#"{"task":{"taskId":"t-v1"},"taskId":"t-v2"}"#.utf8)) == .some("t-v2"))
        #expect(
            MCPJSON.extractTaskID(from: Data(#"{"taskId":null,"task":{"taskId":"t-v1"}}"#.utf8)) == .some("t-v1"))
        #expect(MCPJSON.extractTaskID(from: Data(#"{}"#.utf8)) == .some(nil))
        #expect(MCPJSON.extractTaskID(from: Data(#"{"task":{}}"#.utf8)) == .some(nil))
        #expect(MCPJSON.extractTaskID(from: Data(#"{"task":null}"#.utf8)) == .some(nil))
        #expect(MCPJSON.extractTaskID(from: Data(#"{"taskId":123}"#.utf8)) == .some(nil))
        #expect(
            MCPJSON.extractTaskID(from: Data(#"{"content":[{"type":"text","text":"\#(largePad)"}]}"#.utf8))
                == .some(nil))
        #expect(MCPJSON.extractTaskID(from: Data(#"{"\u0074askId":"escaped"}"#.utf8)) == nil)
        #expect(MCPJSON.extractTaskID(from: Data(#"{"task":{"\u0074askId":"escaped"}}"#.utf8)) == nil)
        #expect(MCPJSON.extractTaskID(from: Data(#"{"taskId":"a","taskId":"b"}"#.utf8)) == nil)
        #expect(MCPJSON.extractTaskID(from: Data(#"{"task":{"taskId":"a","taskId":"b"}}"#.utf8)) == nil)
        #expect(MCPJSON.extractTaskID(from: Data(#"{"taskId":"t-v2"} trailing"#.utf8)) == nil)
        #expect(MCPJSON.extractTaskID(from: Data("not json".utf8)) == nil)

        // Explicit maximumDepth = 512 verifies iterative zero-heap bounds at 511, 512, and 513.
        for (totalDepth, expectScanned) in [(511, true), (512, true), (513, false)] {
            let inner = String(repeating: "[", count: totalDepth - 1) + String(repeating: "]", count: totalDepth - 1)
            let payload = Data(#"{"skip":\#(inner),"taskId":"t-deep"}"#.utf8)
            let extracted = MCPJSON.extractTaskID(from: payload, maximumDepth: 512)
            if expectScanned {
                #expect(extracted == .some("t-deep"), "Expected extractTaskID fast path at total depth \(totalDepth)")
            } else {
                #expect(extracted == nil, "Expected extractTaskID nil at total depth \(totalDepth)")
            }
        }

        // Default Value.maximumCodingDepth (80) with enclosingDepth = 1: both the unescaped fast
        // path and the escaped-key fallback in Client.extractAbandonedTaskID enforce identical
        // depth bounds matching full-envelope JSONDecoder.
        let maxDepth = Value.maximumCodingDepth
        let atLimitInner = String(repeating: "[", count: maxDepth - 2) + String(repeating: "]", count: maxDepth - 2)
        let overLimitInner = String(repeating: "[", count: maxDepth - 1) + String(repeating: "]", count: maxDepth - 1)

        // Unescaped key path: succeeds at limit, returns nil at limit+1 (matching fallback).
        let unescapedAtLimit = Data(#"{"taskId":"t-limit","deep":\#(atLimitInner)}"#.utf8)
        let unescapedOverLimit = Data(#"{"taskId":"t-over","deep":\#(overLimitInner)}"#.utf8)
        #expect(MCPJSON.extractTaskID(from: unescapedAtLimit, enclosingDepth: 1) == .some("t-limit"))
        #expect(Client.extractAbandonedTaskID(from: unescapedAtLimit) == "t-limit")
        #expect(MCPJSON.extractTaskID(from: unescapedOverLimit, enclosingDepth: 1) == nil)
        #expect(Client.extractAbandonedTaskID(from: unescapedOverLimit) == nil)

        // Escaped key path (falls back to parseValue / JSONDecoder): identical limit & limit+1 behavior.
        let atLimitResult = Data(#"{"\u0074askId":"t-limit","deep":\#(atLimitInner)}"#.utf8)
        let overLimitResult = Data(#"{"\u0074askId":"t-over","deep":\#(overLimitInner)}"#.utf8)
        let atLimitEnvelope = Data(#"{"jsonrpc":"2.0","id":1,"result":{"\u0074askId":"t-limit","deep":\#(atLimitInner)}}"#.utf8)
        let overLimitEnvelope = Data(#"{"jsonrpc":"2.0","id":1,"result":{"\u0074askId":"t-over","deep":\#(overLimitInner)}}"#.utf8)

        #expect(MCPJSON.extractTaskID(from: atLimitResult, enclosingDepth: 1) == nil)
        #expect(Client.extractAbandonedTaskID(from: atLimitResult) == "t-limit")
        let decodedEnvelope = try JSONDecoder().decode(Response<AnyMethod>.self, from: atLimitEnvelope)
        if case .success(let value) = decodedEnvelope.result {
            #expect(value.objectValue?["taskId"]?.stringValue == "t-limit")
        } else {
            Issue.record("Expected success response at extractAbandonedTaskID depth limit")
        }

        #expect(MCPJSON.extractTaskID(from: overLimitResult, enclosingDepth: 1) == nil)
        #expect(Client.extractAbandonedTaskID(from: overLimitResult) == nil)
        for dec in [JSONDecoder(), MCPJSON.makeDecoder()] {
            expectDataCorrupted { _ = try dec.decode(Response<AnyMethod>.self, from: overLimitEnvelope) }
        }
    }

    private static func valuesMatchBitForBit(_ lhs: Value, _ rhs: Value) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            return a.bitPattern == b.bitPattern
        case (.string(let a), .string(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            return a.count == b.count && zip(a, b).allSatisfy(valuesMatchBitForBit)
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for (k, v) in a {
                guard let bv = b[k], valuesMatchBitForBit(v, bv) else { return false }
            }
            return true
        default:
            return false
        }
    }

    @Test("Seeded differential test: MCPJSON.parseValue matches JSONDecoder across randomized JSON shapes and boundary depths")
    func parseValueSeededDifferentialParity() throws {
        struct SplitMix64 {
            private var state: UInt64
            init(seed: UInt64) { self.state = seed }
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
            mutating func int(in range: ClosedRange<Int>) -> Int {
                let span = UInt64(range.upperBound - range.lowerBound + 1)
                return range.lowerBound + Int(next() % span)
            }
        }

        let sixtyFourBitFastLiterals = [
            "2147483648.0", "-2147483649.0",
            "9007199254740991.0", "-9007199254740991.0",
        ]
        var fastPathNumberLiterals: [String] = [
            "0", "-0", "1", "-1", "42", "-99999",
            "\(Int.max)", "\(Int.min)",
            "0.0", "-0.0", "1.0", "-1.0", "17.000", "1e2", "-1e2", "1.25e+2", "10e-1",
            "2147483647.0", "-2147483648.0",
            "0.5", "-0.25", "1.5", "3.141592653589793", "1e-5", "-2.5e-3", "1.25e+1",
        ]
        #if _pointerBitWidth(_64)
            fastPathNumberLiterals += sixtyFourBitFastLiterals
        #endif
        var mixedNumberLiterals: [String] = fastPathNumberLiterals + [
            "9007199254740992.0", "-9007199254740992.0", "9007199254740993.0",
            "1e18", "1e20", "9223372036854775808", "-9223372036854775809",
        ]
        #if !_pointerBitWidth(_64)
            mixedNumberLiterals += sixtyFourBitFastLiterals
        #endif
        let stringLiterals: [String] = [
            #""""#,
            #""plain""#,
            #""with/slashes/and:colons""#,
            #""esc\n\t\r\b\f\"\\\/""#,
            #""bmp-\u0041\u00e9\u2603""#,
            #""surrogates-\uD83D\uDE00\uD834\uDD1E""#,
            #""utf8-café-日本語-🚀""#,
            #""nul-\u0000-end""#,
        ]
        let keyLiterals: [String] = [
            "a", "b", "c", "k\\n1", "u\\u0041", "s\\uD83D\\uDE00", "slash\\/k", "café",
        ]
        let whitespaces = ["", " ", "\t", "\n ", "\r\n"]

        func randomJSON(
            rng: inout SplitMix64,
            depth: Int,
            maxDepth: Int,
            numbers: [String]
        ) -> String {
            let ws = whitespaces[rng.int(in: 0...(whitespaces.count - 1))]
            let kind = depth >= maxDepth ? rng.int(in: 0...4) : rng.int(in: 0...7)
            switch kind {
            case 0:
                return ws + "null"
            case 1:
                return ws + "true"
            case 2:
                return ws + "false"
            case 3:
                return ws + numbers[rng.int(in: 0...(numbers.count - 1))]
            case 4:
                return ws + stringLiterals[rng.int(in: 0...(stringLiterals.count - 1))]
            case 5:
                let count = rng.int(in: 0...4)
                var parts: [String] = []
                parts.reserveCapacity(count)
                for _ in 0..<count {
                    parts.append(randomJSON(rng: &rng, depth: depth + 1, maxDepth: maxDepth, numbers: numbers))
                }
                return ws + "[" + parts.joined(separator: ",") + "]"
            default:
                let count = rng.int(in: 0...4)
                var parts: [String] = []
                parts.reserveCapacity(count)
                for i in 0..<count {
                    let baseKey = keyLiterals[rng.int(in: 0...(keyLiterals.count - 1))]
                    // Suffix with unique index so generated objects have unique keys.
                    let key = "\"\(baseKey)_\(i)\""
                    let val = randomJSON(rng: &rng, depth: depth + 1, maxDepth: maxDepth, numbers: numbers)
                    parts.append("\(key):\(val)")
                }
                return ws + "{" + parts.joined(separator: ",") + "}"
            }
        }

        let decoder = JSONDecoder()
        var rng = SplitMix64(seed: 0x5EED_CAFE_BEEF_1234)

        // 1. Fast-path-only corpus: every generated document must stay on the fast path
        //    and match JSONDecoder bit-for-bit.
        for _ in 0..<200 {
            let json = randomJSON(rng: &rng, depth: 0, maxDepth: 5, numbers: fastPathNumberLiterals)
            let data = Data(json.utf8)
            let fast = try #require(MCPJSON.parseValue(data), "Expected fast path for: \(json)")
            let expected = try decoder.decode(Value.self, from: data)
            #expect(Self.valuesMatchBitForBit(fast, expected), "Mismatch for: \(json)")
        }

        // 2. Mixed corpus including >=2^53 whole floats and Int overflows: whenever parseValue
        //    returns non-nil it must match JSONDecoder bit-for-bit.
        var mixedFastHits = 0
        var mixedFallbacks = 0
        for _ in 0..<100 {
            let json = randomJSON(rng: &rng, depth: 0, maxDepth: 5, numbers: mixedNumberLiterals)
            let data = Data(json.utf8)
            let expected = try decoder.decode(Value.self, from: data)
            if let fast = MCPJSON.parseValue(data) {
                mixedFastHits += 1
                #expect(Self.valuesMatchBitForBit(fast, expected), "Mismatch for: \(json)")
            } else {
                mixedFallbacks += 1
            }
        }
        #expect(mixedFastHits > 0)
        #expect(mixedFallbacks > 0)

        // 3. Randomized nesting around Value.maximumCodingDepth (max-2...max+2).
        let limit = Value.maximumCodingDepth
        for targetDepth in (limit - 2)...(limit + 2) {
            for _ in 0..<6 {
                var open = ""
                var close = ""
                for _ in 0..<targetDepth {
                    if rng.int(in: 0...1) == 0 {
                        open.append(#"{"k":"#)
                        close.append("}")
                    } else {
                        open.append("[")
                        close.append("]")
                    }
                }
                let leaf = fastPathNumberLiterals[rng.int(in: 0...(fastPathNumberLiterals.count - 1))]
                let data = Data((open + leaf + String(close.reversed())).utf8)
                if targetDepth <= limit {
                    let fast = try #require(MCPJSON.parseValue(data))
                    let expected = try decoder.decode(Value.self, from: data)
                    #expect(Self.valuesMatchBitForBit(fast, expected))
                } else {
                    #expect(MCPJSON.parseValue(data) == nil)
                    #expect(throws: DecodingError.self) {
                        _ = try decoder.decode(Value.self, from: data)
                    }
                }
            }
        }
    }

    @Test("MCPJSON.parseValue matches JSONDecoder on large arrays and objects")
    func parseValueLargeCollectionParity() throws {
        let decoder = JSONDecoder()

        let arrayElements = (0..<2_000).map { i in
            #"{"i":\#(i),"label":"item-\#(i)","ok":\#(i.isMultiple(of: 2) ? "true" : "false")}"#
        }
        let largeArrayData = Data(("[" + arrayElements.joined(separator: ",") + "]").utf8)
        let fastArray = try #require(MCPJSON.parseValue(largeArrayData))
        let expectedArray = try decoder.decode(Value.self, from: largeArrayData)
        #expect(fastArray == expectedArray)

        let objectEntries = (0..<1_000).map { i in
            #""k\#(i)":{"v":\#(i),"s":"val-\#(i)"}"#
        }
        let largeObjectData = Data(("{" + objectEntries.joined(separator: ",") + "}").utf8)
        let fastObject = try #require(MCPJSON.parseValue(largeObjectData))
        let expectedObject = try decoder.decode(Value.self, from: largeObjectData)
        #expect(fastObject == expectedObject)
    }

    @Test("Value(encoding:) matches JSONDecoder across fast-path, fallback, and maximumCodingDepth boundary")
    func valueInitEncodingParity() throws {
        struct FastPayload: Encodable {
            let name: String
            let count: Int
            let ratio: Double
            let whole: Double
            let negZero: Double
            let nested: [String: String]
        }
        struct FallbackPayload: Encodable {
            let largeExp: Double
            let huge: Double
        }
        indirect enum NestedEncodable: Encodable {
            case leaf(Int)
            case wrap(NestedEncodable)

            func encode(to encoder: any Encoder) throws {
                switch self {
                case .leaf(let n):
                    var c = encoder.singleValueContainer()
                    try c.encode(n)
                case .wrap(let inner):
                    var c = encoder.unkeyedContainer()
                    try c.encode(inner)
                }
            }

            static func depth(_ n: Int) -> NestedEncodable {
                var node: NestedEncodable = .leaf(1)
                for _ in 0..<n { node = .wrap(node) }
                return node
            }
        }

        let fastSample = FastPayload(
            name: "a\"b\\c\nd/e",
            count: 42,
            ratio: 0.25,
            whole: 1.0,
            negZero: -0.0,
            nested: ["k": "v"])
        let fastEncoded = try MCPJSON.makeEncoder().encode(fastSample)
        #expect(MCPJSON.parseValue(fastEncoded) != nil)
        #expect(Self.valuesMatchBitForBit(try Value(encoding: fastSample), try JSONDecoder().decode(Value.self, from: fastEncoded)))

        let fallbackSample = FallbackPayload(largeExp: 1e18, huge: 1e200)
        let fallbackEncoded = try MCPJSON.makeEncoder().encode(fallbackSample)
        #expect(MCPJSON.parseValue(fallbackEncoded) == nil)
        #expect(Self.valuesMatchBitForBit(try Value(encoding: fallbackSample), try JSONDecoder().decode(Value.self, from: fallbackEncoded)))

        // Nesting depth parity: Value(encoding:) accepts Value.maximumCodingDepth (and can re-encode it)
        // and rejects Value.maximumCodingDepth + 1 with DecodingError.dataCorrupted.
        let atLimit = try Value(encoding: NestedEncodable.depth(Value.maximumCodingDepth))
        _ = try MCPJSON.makeEncoder().encode(atLimit)
        #expect(throws: DecodingError.self) {
            _ = try Value(encoding: NestedEncodable.depth(Value.maximumCodingDepth + 1))
        }
    }

    private func expectDataCorrupted(
        _ block: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        do {
            try block()
            Issue.record("Expected DecodingError.dataCorrupted", sourceLocation: sourceLocation)
        } catch DecodingError.dataCorrupted {
            // Expected.
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)", sourceLocation: sourceLocation)
        }
    }
}
