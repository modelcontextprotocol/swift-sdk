import Foundation
import Testing

@testable import MCP

@Suite("Value Tests")
struct ValueTests {

    // MARK: - numberValue

    @Test("numberValue returns the underlying Int promoted to Double")
    func numberValueFromInt() {
        #expect(Value.int(0).numberValue == 0.0)
        #expect(Value.int(42).numberValue == 42.0)
        #expect(Value.int(-7).numberValue == -7.0)
    }

    @Test("numberValue returns the underlying Double unchanged")
    func numberValueFromDouble() {
        #expect(Value.double(0.0).numberValue == 0.0)
        #expect(Value.double(0.5).numberValue == 0.5)
        #expect(Value.double(-1.25).numberValue == -1.25)
    }

    @Test("numberValue returns nil for non-numeric cases")
    func numberValueNilForNonNumeric() {
        #expect(Value.null.numberValue == nil)
        #expect(Value.bool(true).numberValue == nil)
        #expect(Value.string("42").numberValue == nil)
        #expect(Value.array([.int(1)]).numberValue == nil)
        #expect(Value.object(["x": .int(1)]).numberValue == nil)
    }

    // MARK: - JSON round-trip

    @Test("numberValue survives a JSON round-trip of a whole-number Double")
    func numberValueSurvivesJSONRoundTripWholeNumber() throws {
        // The motivating case: Value.double(0) encodes as JSON `0`, the
        // decoder picks Int first, so doubleValue is nil but numberValue
        // still returns the number.
        let encoded = try JSONEncoder().encode(Value.double(0))
        let decoded = try JSONDecoder().decode(Value.self, from: encoded)
        #expect(decoded.doubleValue == nil, "whole-number Double round-trips through Int")
        #expect(decoded.intValue == 0)
        #expect(decoded.numberValue == 0.0)
    }

    @Test("numberValue handles a typical coordinate array round-trip")
    func numberValueHandlesCoordinateArrayRoundTrip() throws {
        // [0, 0, 1] is the natural JSON shape for a unit Z direction —
        // the exact case that hits the Int/Double decoding gotcha.
        let original: Value = .array([.double(0), .double(0), .double(1)])
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Value.self, from: encoded)
        guard let arr = decoded.arrayValue, arr.count == 3 else {
            Issue.record("expected 3-element array, got \(decoded)")
            return
        }
        #expect(arr[0].numberValue == 0.0)
        #expect(arr[1].numberValue == 0.0)
        #expect(arr[2].numberValue == 1.0)
    }

    @Test("numberValue returns the fractional value when JSON carries a decimal")
    func numberValueHandlesFractional() throws {
        let encoded = try JSONEncoder().encode(Value.double(0.5))
        let decoded = try JSONDecoder().decode(Value.self, from: encoded)
        #expect(decoded.doubleValue == 0.5)
        #expect(decoded.numberValue == 0.5)
    }

    // MARK: - Strings

    @Test(
        "A string stays a string and encodes back to the same JSON string",
        arguments: [
            "data:,hi",
            "data:text/plain;base64,aGk=",
            "data:image/png;base64,iVBORw0KGgo=",
            "data: 3 rows, 2 columns",
            "data:text/plain,a%20b",
            "DATA:,hi",
        ])
    func stringStaysString(_ string: String) throws {
        let json = "\"\(string)\""
        let value = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        #expect(value == .string(string))
        #expect(value.stringValue == string)
        #expect(try wireString(value) == json)
        #expect(try Value(encoding: string) == .string(string))
    }

    @Test("An object of data: strings decodes and re-encodes unchanged")
    func objectOfDataURLStrings() throws {
        let json = #"{"a":"data:,x","b":["data:,y"],"c":{"d":"data:,z"}}"#
        let value = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        #expect(value == ["a": "data:,x", "b": ["data:,y"], "c": ["d": "data:,z"]])
        #expect(try wireString(value) == json)
    }

    @Test("Lenient scalar decoders decode Bool, Int, and Double before String")
    func lenientScalarDecoderPreservesTypedScalars() throws {
        // Simulates decoders like Yams.YAMLDecoder whose singleValueContainer can decode
        // any scalar token as String as well as its typed scalar representation.
        struct LenientScalarDecoder: Decoder {
            let token: String
            var codingPath: [CodingKey] { [] }
            var userInfo: [CodingUserInfoKey: Any] { [:] }
            func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
                throw DecodingError.typeMismatch(type, .init(codingPath: [], debugDescription: "scalar"))
            }
            func unkeyedContainer() throws -> UnkeyedDecodingContainer {
                throw DecodingError.typeMismatch([Any].self, .init(codingPath: [], debugDescription: "scalar"))
            }
            func singleValueContainer() throws -> SingleValueDecodingContainer {
                Container(token: token)
            }
            struct Container: SingleValueDecodingContainer {
                let token: String
                var codingPath: [CodingKey] { [] }
                func decodeNil() -> Bool { token == "null" }
                func decode(_ type: Bool.Type) throws -> Bool {
                    if token == "true" { return true }
                    if token == "false" { return false }
                    throw DecodingError.typeMismatch(type, .init(codingPath: [], debugDescription: "not bool"))
                }
                func decode(_ type: String.Type) throws -> String { token }
                func decode(_ type: Double.Type) throws -> Double {
                    guard let v = Double(token) else {
                        throw DecodingError.typeMismatch(type, .init(codingPath: [], debugDescription: "not double"))
                    }
                    return v
                }
                func decode(_ type: Int.Type) throws -> Int {
                    guard let v = Int(token) else {
                        throw DecodingError.typeMismatch(type, .init(codingPath: [], debugDescription: "not int"))
                    }
                    return v
                }
                func decode(_ type: Float.Type) throws -> Float { fatalError() }
                func decode(_ type: Int8.Type) throws -> Int8 { fatalError() }
                func decode(_ type: Int16.Type) throws -> Int16 { fatalError() }
                func decode(_ type: Int32.Type) throws -> Int32 { fatalError() }
                func decode(_ type: Int64.Type) throws -> Int64 { fatalError() }
                func decode(_ type: UInt.Type) throws -> UInt { fatalError() }
                func decode(_ type: UInt8.Type) throws -> UInt8 { fatalError() }
                func decode(_ type: UInt16.Type) throws -> UInt16 { fatalError() }
                func decode(_ type: UInt32.Type) throws -> UInt32 { fatalError() }
                func decode(_ type: UInt64.Type) throws -> UInt64 { fatalError() }
                func decode<T: Decodable>(_ type: T.Type) throws -> T {
                    throw DecodingError.typeMismatch(type, .init(codingPath: [], debugDescription: "scalar"))
                }
            }
        }

        #expect(try Value(from: LenientScalarDecoder(token: "null")) == .null)
        #expect(try Value(from: LenientScalarDecoder(token: "true")) == .bool(true))
        #expect(try Value(from: LenientScalarDecoder(token: "42")) == .int(42))
        #expect(try Value(from: LenientScalarDecoder(token: "1.5")) == .double(1.5))
        #expect(try Value(from: LenientScalarDecoder(token: "hello")) == .string("hello"))
    }

    // MARK: - Nesting Depth Bounds

    private static func nestedObjectJSON(depth: Int, leaf: String = "1") -> Data {
        let open = String(repeating: #"{"a":"#, count: depth)
        let close = String(repeating: "}", count: depth)
        return Data((open + leaf + close).utf8)
    }

    private static func nestedArrayJSON(depth: Int, leaf: String = "1") -> Data {
        let open = String(repeating: "[", count: depth)
        let close = String(repeating: "]", count: depth)
        return Data((open + leaf + close).utf8)
    }

    private static func alternatingNestedJSON(depth: Int, leaf: String = "1") -> Data {
        var prefix = ""
        var suffix = ""
        prefix.reserveCapacity(depth * 5)
        suffix.reserveCapacity(depth)
        for level in 0..<depth {
            if level.isMultiple(of: 2) {
                prefix.append(#"{"a":"#)
                suffix.append("}")
            } else {
                prefix.append("[")
                suffix.append("]")
            }
        }
        return Data((prefix + leaf + String(suffix.reversed())).utf8)
    }

    private static func programmaticNestedObject(depth: Int, leaf: Value = .int(1)) -> Value {
        var value = leaf
        for _ in 0..<depth {
            value = .object(["a": value])
        }
        return value
    }

    private static func programmaticNestedArray(depth: Int, leaf: Value = .int(1)) -> Value {
        var value = leaf
        for _ in 0..<depth {
            value = .array([value])
        }
        return value
    }

    @Test("Value decodes and re-encodes at maximumCodingDepth boundary")
    func nestingAtMaximumDepthSucceeds() async throws {
        let decoder = JSONDecoder()
        let encoder = MCPJSON.makeSortedEncoder()
        let limit = Value.maximumCodingDepth

        for payload in [
            Self.nestedObjectJSON(depth: limit),
            Self.nestedObjectJSON(depth: limit - 1, leaf: "{}"),
            Self.nestedArrayJSON(depth: limit),
            Self.nestedArrayJSON(depth: limit - 1, leaf: "[]"),
            Self.alternatingNestedJSON(depth: limit),
        ] {
            let decoded = try decoder.decode(Value.self, from: payload)
            let reencoded = try encoder.encode(decoded)
            #expect(reencoded == payload)
            let roundTripped = try decoder.decode(Value.self, from: reencoded)
            #expect(roundTripped == decoded)
            #expect(roundTripped.hashValue == decoded.hashValue)
        }
    }

    @Test("Value rejects nesting past maximumCodingDepth with DecodingError and preserves codingPath")
    func nestingPastMaximumDepthThrowsDecodingError() async {
        let decoder = JSONDecoder()
        let limit = Value.maximumCodingDepth

        // Exact boundary + 1 (both leaf-bearing and empty innermost container).
        for payload in [
            Self.nestedObjectJSON(depth: limit + 1),
            Self.nestedObjectJSON(depth: limit, leaf: "{}"),
            Self.nestedArrayJSON(depth: limit + 1),
            Self.nestedArrayJSON(depth: limit, leaf: "[]"),
            Self.alternatingNestedJSON(depth: limit + 1),
        ] {
            do {
                _ = try decoder.decode(Value.self, from: payload)
                Issue.record("Expected DecodingError.dataCorrupted when exceeding maximumCodingDepth")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.count == limit)
                #expect(context.debugDescription.contains("nesting depth"))
            } catch {
                Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
            }
        }
    }

    @Test("Deeply nested JSON fails with DecodingError on unit decode")
    func deeplyNestedJSONUnitDecode() async {
        let decoder = JSONDecoder()
        for depth in [300, 450, 512] {
            for payload in [
                Self.nestedObjectJSON(depth: depth),
                Self.nestedArrayJSON(depth: depth),
                Self.alternatingNestedJSON(depth: depth),
            ] {
                #expect(throws: DecodingError.self) {
                    _ = try decoder.decode(Value.self, from: payload)
                }
            }
        }
    }

    @Test("Outer Decodable containers count toward Value.maximumCodingDepth on decode and encode")
    func outerContainerDepthCountsTowardLimit() async throws {
        struct Wrapper: Codable, Equatable {
            let payload: Value
        }

        let decoder = JSONDecoder()
        let encoder = MCPJSON.makeSortedEncoder()
        let innerLimit = Value.maximumCodingDepth - 1

        let atLimit = Data(#"{"payload":"#.utf8) + Self.nestedObjectJSON(depth: innerLimit) + Data("}".utf8)
        let decoded = try decoder.decode(Wrapper.self, from: atLimit)
        let reencoded = try encoder.encode(decoded)
        #expect(reencoded == atLimit)

        let overLimit = Data(#"{"payload":"#.utf8) + Self.nestedObjectJSON(depth: innerLimit + 1) + Data("}".utf8)
        do {
            _ = try decoder.decode(Wrapper.self, from: overLimit)
            Issue.record("Expected DecodingError.dataCorrupted when Wrapper exceeds maximumCodingDepth")
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.count == Value.maximumCodingDepth)
        }

        let overWrapper = Wrapper(payload: Self.programmaticNestedObject(depth: innerLimit + 1))
        do {
            _ = try encoder.encode(overWrapper)
            Issue.record("Expected EncodingError.invalidValue when Wrapper exceeds maximumCodingDepth")
        } catch EncodingError.invalidValue(_, let context) {
            #expect(context.codingPath.count == Value.maximumCodingDepth)
        }
    }

    @Test("Value preserves object keys under non-default keyDecodingStrategy and keyEncodingStrategy")
    func keyStrategiesPreserveObjectKeysVerbatim() throws {
        let snakeDecoder = JSONDecoder()
        snakeDecoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try snakeDecoder.decode(
            Value.self,
            from: Data(#"{"foo_bar":1,"fooBar":2,"nested_obj":{"additional_properties":true}}"#.utf8))
        #expect(
            decoded
                == .object([
                    "foo_bar": .int(1),
                    "fooBar": .int(2),
                    "nested_obj": .object(["additional_properties": .bool(true)]),
                ]))

        let snakeEncoder = JSONEncoder()
        snakeEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        snakeEncoder.keyEncodingStrategy = .convertToSnakeCase
        let encoded = try snakeEncoder.encode(
            Value.object([
                "camelKey": .int(1),
                "nestedObj": .object(["additionalProperties": .bool(true)]),
            ]))
        #expect(
            String(decoding: encoded, as: UTF8.self)
                == #"{"camelKey":1,"nestedObj":{"additionalProperties":true}}"#)
    }

    @Test("Wide objects and arrays decode and compare linearly without excessive copying")
    func wideObjectsAndArraysDecodeCleanly() throws {
        let pairCount = 4_000
        let objBody = (0..<pairCount).map { #""k\#($0)":\#($0)"# }.joined(separator: ",")
        let decodedObj = try JSONDecoder().decode(Value.self, from: Data(("{" + objBody + "}").utf8))
        #expect(decodedObj.objectValue?.count == pairCount)
        #expect(decodedObj.objectValue?["k0"] == .int(0))
        #expect(decodedObj.objectValue?["k\(pairCount - 1)"] == .int(pairCount - 1))

        let elemCount = 8_000
        let arrBody = (0..<elemCount).map(String.init).joined(separator: ",")
        let decodedArr = try JSONDecoder().decode(Value.self, from: Data(("[" + arrBody + "]").utf8))
        #expect(decodedArr.arrayValue?.count == elemCount)
        #expect(decodedArr == decodedArr)
        #expect(decodedArr.hashValue == decodedArr.hashValue)
    }

    @Test("Value.encode rejects values deeper than maximumCodingDepth and equality/hashing/description stay iterative")
    func deepProgrammaticValueEncodeEqualityAndHashing() async {
        let encoder = JSONEncoder()
        let limit = Value.maximumCodingDepth
        let deepObj = Self.programmaticNestedObject(depth: 300)
        let deepObjCopy = Self.programmaticNestedObject(depth: 300)
        let deepObjDiff = Self.programmaticNestedObject(depth: 300, leaf: .int(2))
        let deepArr = Self.programmaticNestedArray(depth: 300)

        for (candidate, label) in [
            (deepObj, "deepObj"),
            (deepArr, "deepArr"),
            (Self.programmaticNestedObject(depth: limit + 1), "objLimit+1"),
            (Self.programmaticNestedObject(depth: limit, leaf: .object([:])), "objEmptyLimit+1"),
            (Self.programmaticNestedArray(depth: limit + 1), "arrLimit+1"),
            (Self.programmaticNestedArray(depth: limit, leaf: .array([])), "arrEmptyLimit+1"),
        ] {
            do {
                _ = try encoder.encode(candidate)
                Issue.record("Expected EncodingError.invalidValue for \(label)")
            } catch EncodingError.invalidValue(_, let context) {
                #expect(context.codingPath.count == limit, "Wrong codingPath depth for \(label)")
                #expect(context.debugDescription.contains("nesting depth"))
                // Formatting the thrown error (which contains the deep Value) must not overflow the stack.
                let formatted = String(describing: EncodingError.invalidValue(candidate, context))
                #expect(!formatted.isEmpty)
            } catch {
                Issue.record("Expected EncodingError.invalidValue for \(label), got \(error)")
            }
        }

        // Iterative Equatable, Hashable, and CustomStringConvertible handle deep programmatic Values safely.
        #expect(deepObj == deepObjCopy)
        #expect(deepObj != deepObjDiff)
        #expect(deepObj.hashValue == deepObjCopy.hashValue)
        #expect(deepArr == Self.programmaticNestedArray(depth: 300))
        #expect(deepArr != deepObj)
        #expect(deepObj.description.hasPrefix(#"["a": ["#))
        #expect(deepArr.description.hasPrefix("[[["))
    }

    @Test("Iterative Value Hashable and Equatable preserve IEEE 754, cross-type, description, and Int precision semantics")
    func iterativeHashAndScalarInvariants() throws {
        let a: Value = .object([
            "first": .object(["x": .int(1), "y": .array([.null, .bool(true), .double(1.5), .string("hi")])]),
            "second": .object([:]),
            "third": .array([]),
        ])
        let b: Value = .object([
            "third": .array([]),
            "second": .object([:]),
            "first": .object(["y": .array([.null, .bool(true), .double(1.5), .string("hi")]), "x": .int(1)]),
        ])
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(Set([a, b]).count == 1)

        // IEEE 754 floating-point edge cases: NaN != NaN (top-level and nested), -0.0 == +0.0 with equal hash.
        #expect(Value.double(.nan) != Value.double(.nan))
        #expect(Value.array([.double(.nan)]) != Value.array([.double(.nan)]))
        #expect(Value.object(["n": .double(.nan)]) != Value.object(["n": .double(.nan)]))
        #expect(Value.double(0.0) == Value.double(-0.0))
        #expect(Value.double(0.0).hashValue == Value.double(-0.0).hashValue)
        #expect(Value.array([.double(0.0)]) == Value.array([.double(-0.0)]))
        #expect(Value.array([.double(0.0)]).hashValue == Value.array([.double(-0.0)]).hashValue)

        // Cross-type scalar inequality (top-level and nested).
        #expect(Value.int(0) != Value.double(0.0))
        #expect(Value.int(1) != Value.double(1.0))
        #expect(Value.bool(true) != Value.int(1))
        #expect(Value.array([.int(1)]) != Value.array([.double(1.0)]))
        #expect(Value.object(["x": .bool(false)]) != Value.object(["x": .int(0)]))

        // Description formatting matches Swift Array/Dictionary conventions,
        // including post-pop ", " separators across multi-branch nested trees.
        #expect(Value.array([]).description == "[]")
        #expect(Value.object([:]).description == "[:]")
        #expect(Value.array([.int(1), .string("a"), .null, .array([])]).description == "[1, a, , []]")
        #expect(Value.object(["k": .array([.int(2)])]).description == #"["k": [2]]"#)
        let multiBranchArr: Value = .array([
            .array([.int(1), .int(2)]),
            .object(["a": .array([.int(3), .object(["inner": .int(4)])])]),
            .array([]),
            .int(5),
        ])
        #expect(multiBranchArr.description == #"[[1, 2], ["a": [3, ["inner": 4]]], [], 5]"#)
        let multiKeyObj: Value = .object([
            "x": .array([.int(1), .int(2)]),
            "y": .object(["z": .string("ok")]),
        ])
        let validMultiKeyDescriptions: Set<String> = [
            #"["x": [1, 2], "y": ["z": ok]]"#,
            #"["y": ["z": ok], "x": [1, 2]]"#,
        ]
        #expect(validMultiKeyDescriptions.contains(multiKeyObj.description))

        // Multi-branch trees with trailing siblings verify stack push/pop and commutative hash merges.
        let multiTreeA: Value = .array([
            .object([
                "first": .array([.object(["k1": .int(1), "k2": .array([.int(2), .int(3)])]), .string("after-obj")]),
                "second": .object(["m": .array([.bool(true), .null]), "n": .object(["p": .double(2.5)])]),
            ]),
            .array([.array([.int(10)]), .int(20)]),
            .string("trailing-sibling"),
        ])
        let multiTreeAPermuted: Value = .array([
            .object([
                "second": .object(["n": .object(["p": .double(2.5)]), "m": .array([.bool(true), .null])]),
                "first": .array([.object(["k2": .array([.int(2), .int(3)]), "k1": .int(1)]), .string("after-obj")]),
            ]),
            .array([.array([.int(10)]), .int(20)]),
            .string("trailing-sibling"),
        ])
        let multiTreeDiffArrayTail: Value = .array([
            .object([
                "first": .array([.object(["k1": .int(1), "k2": .array([.int(2), .int(3)])]), .string("after-obj")]),
                "second": .object(["m": .array([.bool(true), .null]), "n": .object(["p": .double(2.5)])]),
            ]),
            .array([.array([.int(10)]), .int(20)]),
            .string("different-tail"),
        ])
        let multiTreeDiffObjectSibling: Value = .array([
            .object([
                "first": .array([.object(["k1": .int(1), "k2": .array([.int(2), .int(3)])]), .string("after-obj")]),
                "second": .object(["m": .array([.bool(true), .null]), "n": .object(["p": .double(9.5)])]),
            ]),
            .array([.array([.int(10)]), .int(20)]),
            .string("trailing-sibling"),
        ])
        #expect(multiTreeA == multiTreeAPermuted)
        #expect(multiTreeA.hashValue == multiTreeAPermuted.hashValue)
        #expect(Set([multiTreeA, multiTreeAPermuted]).count == 1)
        #expect(multiTreeA != multiTreeDiffArrayTail)
        #expect(multiTreeA != multiTreeDiffObjectSibling)

        #if _pointerBitWidth(_64)
            // Integers above 2^53 keep full 64-bit precision (Int tried before Double).
            let bigInt = 9_007_199_254_740_993
            let decoded = try JSONDecoder().decode(Value.self, from: Data(#"{"n":9007199254740993,"z":null}"#.utf8))
            #expect(decoded.objectValue?["n"] == .int(bigInt))
            #expect(decoded.objectValue?["z"] == .null)
        #else
            let decoded = try JSONDecoder().decode(Value.self, from: Data(#"{"n":2147483647,"z":null}"#.utf8))
            #expect(decoded.objectValue?["n"] == .int(Int.max))
            #expect(decoded.objectValue?["z"] == .null)
        #endif
    }

    @Test("Server.decodeFastRequest, Request.init(from:), and Message.init(from:) enforce identical _meta nesting bounds")
    func decodeFastRequestAndRequestMetaDepthParity() throws {
        let decoder = JSONDecoder()
        // Total envelope depth before field value inside params._meta: root (1) + params (2) + _meta (3).
        let maxFieldDepth = Value.maximumCodingDepth - 3

        let prefix = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":"#
        let atLimitMeta = Data(#"{"x":"#.utf8) + Self.nestedObjectJSON(depth: maxFieldDepth) + Data("}".utf8)
        let atLimitBody = Data(prefix.utf8) + atLimitMeta + Data("}}".utf8)
        let atLimitRange = prefix.utf8.count..<(prefix.utf8.count + atLimitMeta.count)

        let fastAt = try #require(
            Server.decodeFastRequest(atLimitBody, id: .number(1), method: Ping.name, paramsMetaRange: atLimitRange, decoder: decoder))
        let typedAt = try decoder.decode(Request<Ping>.self, from: atLimitBody)
        #expect(fastAt.request.meta == typedAt.meta)
        #expect(typedAt.meta?["x"] != nil)

        // One container deeper must fail BOTH decodeFastRequest AND Request.init(from:) (never silently dropping meta).
        let overLimitMeta = Data(#"{"x":"#.utf8) + Self.nestedObjectJSON(depth: maxFieldDepth + 1) + Data("}".utf8)
        let overLimitBody = Data(prefix.utf8) + overLimitMeta + Data("}}".utf8)
        let overLimitRange = prefix.utf8.count..<(prefix.utf8.count + overLimitMeta.count)

        #expect(
            Server.decodeFastRequest(
                overLimitBody, id: .number(1), method: Ping.name, paramsMetaRange: overLimitRange, decoder: decoder)
                == nil)
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Request<Ping>.self, from: overLimitBody)
        }

        // Message<N> (notifications with Empty/NotRequired parameters) enforces the exact same _meta depth boundary.
        let notifPrefix = #"{"jsonrpc":"2.0","method":"notifications/initialized","params":{"_meta":"#
        let notifAtLimit = Data(notifPrefix.utf8) + atLimitMeta + Data("}}".utf8)
        let notifDecoded = try decoder.decode(Message<InitializedNotification>.self, from: notifAtLimit)
        #expect(notifDecoded.meta == typedAt.meta)

        let notifOverLimit = Data(notifPrefix.utf8) + overLimitMeta + Data("}}".utf8)
        do {
            _ = try decoder.decode(Message<InitializedNotification>.self, from: notifOverLimit)
            Issue.record("Expected DecodingError.dataCorrupted for over-depth Message._meta")
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.count == Value.maximumCodingDepth)
            #expect(context.debugDescription.contains("nesting depth"))
        }
    }

    @Test("PendingRequest.decodeResponseResult enforces offset-1 depth parity with full Response decoding")
    func decodeResponseResultOffsetParity() throws {
        let decoder = JSONDecoder()
        // Inside a full JSON-RPC response (`{"jsonrpc":"2.0","id":1,"result":<payload>}`),
        // the outer response object occupies depth 1, so `result` can hold at most maximumCodingDepth - 1 containers.
        let innerLimit = Value.maximumCodingDepth - 1
        let atLimitResult = Self.nestedObjectJSON(depth: innerLimit)
        let overLimitResult = Self.nestedObjectJSON(depth: innerLimit + 1)

        let fullAtLimit = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + atLimitResult + Data("}".utf8)
        let fullOverLimit = Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8) + overLimitResult + Data("}".utf8)

        // Primary decode at exact boundary (total depth == maximumCodingDepth): both succeed identically.
        let fullResponse = try decoder.decode(Response<AnyMethod>.self, from: fullAtLimit)
        let slicedAtLimit: Value = try decodeResponseResult(fromResultData: atLimitResult, as: Value.self, using: decoder)
        if case .success(let expectedValue) = fullResponse.result {
            #expect(slicedAtLimit == expectedValue)
        } else {
            Issue.record("Expected .success response at exact depth limit")
        }

        // Primary decode at boundary + 1 (total depth == maximumCodingDepth + 1): both fail with dataCorrupted.
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Response<AnyMethod>.self, from: fullOverLimit)
        }
        do {
            let _: Value = try decodeResponseResult(fromResultData: overLimitResult, as: Value.self, using: decoder)
            Issue.record("Expected ResultDecodingError for over-limit result payload")
        } catch let error as ResultDecodingError {
            guard case DecodingError.dataCorrupted = error.underlyingError else {
                Issue.record("Expected underlying DecodingError.dataCorrupted, got \(error.underlyingError)")
                return
            }
            #expect(error.rawResult == .null)
        }

        // Fallback `rawResult` decode inside `catch` also applies offset 1:
        // decode as ListTools.Result (missing `tools` key triggers keyNotFound and enters catch).
        do {
            let _: ListTools.Result = try decodeResponseResult(
                fromResultData: atLimitResult, as: ListTools.Result.self, using: decoder)
            Issue.record("Expected ResultDecodingError for missing tools key at limit")
        } catch let error as ResultDecodingError {
            #expect(error.rawResult == slicedAtLimit)
        }

        do {
            let _: ListTools.Result = try decodeResponseResult(
                fromResultData: overLimitResult, as: ListTools.Result.self, using: decoder)
            Issue.record("Expected ResultDecodingError for missing tools key over limit")
        } catch let error as ResultDecodingError {
            #expect(error.rawResult == .null)
        }
    }

    @Test(
        "HTTP transports, JSONRPCMessageKind, and OAuthAuthorizer reject overly nested JSON safely",
        .timeLimit(.minutes(2)))
    func siblingJSONSerializationPathsAreDepthBounded() async throws {
        // 1. JSONRPCMessageKind reports type mismatch (not "out of range") for overly nested container IDs.
        let deepIDPayload =
            Data(#"{"jsonrpc":"2.0","method":"ping","id":"#.utf8)
            + Self.nestedArrayJSON(depth: 300)
            + Data("}".utf8)
        let deepIDKind = try #require(JSONRPCMessageKind(data: deepIDPayload))
        if case .invalid(let method, let id, let reason) = deepIDKind {
            #expect(method == "ping")
            #expect(id == nil)
            #expect(reason == "id must be a string or an integer")
        } else {
            Issue.record("Expected .invalid for deeply nested array id, got \(deepIDKind)")
        }

        // 2. JSONRPCMessageKind.cancelledRequestID handles 480-deep extra params without crashing.
        let deepCancel =
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"req-7","extra":"#.utf8)
            + Self.nestedObjectJSON(depth: 480)
            + Data("}}".utf8)
        #expect(JSONRPCMessageKind.cancelledRequestID(in: deepCancel) == .string("req-7"))

        // 3. MCPJSON.jsonObject rejects depth > maximumCodingDepth (including 480-deep payloads).
        #expect(MCPJSON.jsonObject(with: Self.nestedObjectJSON(depth: Value.maximumCodingDepth)) != nil)
        #expect(MCPJSON.jsonObject(with: Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 1)) == nil)
        #expect(MCPJSON.jsonObject(with: Self.nestedObjectJSON(depth: 480)) == nil)
        // Braces inside JSON string literals must not count as nesting depth.
        let bracesInString = Data((#"{"text":""# + String(repeating: "{", count: 500) + #""}"#).utf8)
        #expect(MCPJSON.jsonObject(with: bracesInString)?["text"] as? String == String(repeating: "{", count: 500))

        // 4. StatelessHTTPServerTransport fallback (duplicate key bypassing TopLevelJSONScanner) handles 480-deep JSON.
        let statelessTransport = StatelessHTTPServerTransport()
        let statelessServer = Server(
            info: .init(name: "stateless-depth", version: "1.0"),
            configuration: .init(protocolVersions: Version.stateless))
        try await statelessServer.start(transport: statelessTransport)
        do {
            let duplicateDeepBody =
                Data(#"{"jsonrpc":"2.0","id":1,"id":2,"method":"ping","params":"#.utf8)
                + Self.nestedObjectJSON(depth: 480)
                + Data("}".utf8)
            let httpReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                    "Mcp-Protocol-Version": "2026-07-28",
                ],
                body: duplicateDeepBody)
            let resp = await statelessTransport.handleRequest(httpReq)
            #expect(resp.statusCode == 400)
        }
        await statelessServer.stop()

        // 5. StatefulHTTPServerTransport handles 480-deep initialize and notifications/cancelled bodies safely.
        let statefulTransport = StatefulHTTPServerTransport()
        let statefulServer = Server(
            info: .init(name: "stateful-depth", version: "1.0"),
            configuration: .init(protocolVersions: Version.handshake))
        try await statefulServer.start(transport: statefulTransport)
        do {
            let deepInit =
                Data(
                    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1.0"},"extra":"#
                        .utf8)
                + Self.nestedObjectJSON(depth: 480)
                + Data("}}".utf8)
            let initReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                ],
                body: deepInit)
            let initResp = await statefulTransport.handleRequest(initReq)
            #expect(initResp.statusCode == 200)
            _ = try #require(initResp.headers[HTTPHeaderName.sessionID])
        } catch {
            await statefulServer.stop()
            throw error
        }
        await statefulServer.stop()

        // Exercise 480-deep notifications/cancelled on a cleanly established session (so server
        // acceptance does not asynchronously clear the session ID).
        let cancelTransport = StatefulHTTPServerTransport()
        let cancelServer = Server(
            info: .init(name: "stateful-cancel-depth", version: "1.0"),
            configuration: .init(protocolVersions: Version.handshake))
        try await cancelServer.start(transport: cancelTransport)
        do {
            let shallowInit = Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1.0"}}}"#
                    .utf8)
            let initReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                ],
                body: shallowInit)
            let initResp = await cancelTransport.handleRequest(initReq)
            #expect(initResp.statusCode == 200)
            let sessionID = try #require(initResp.headers[HTTPHeaderName.sessionID])
            if case .stream(let stream) = initResp.body {
                for try await _ in stream {}
            }

            let cancelReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    HTTPHeaderName.sessionID: sessionID,
                    HTTPHeaderName.protocolVersion: "2025-11-25",
                ],
                body: deepCancel)
            let cancelResp = await cancelTransport.handleRequest(cancelReq)
            #expect(cancelResp.statusCode == 202)
        } catch {
            await cancelServer.stop()
            throw error
        }
        await cancelServer.stop()

        #if HTTPClient
        // 6. OAuthAuthorizer.audiences(of:) enforces maximumCodingDepth even when a top-level "aud" claim is present.
        func jwtWithAudience(innerDepth: Int) -> String {
            let payload =
                Data(#"{"aud":"https://example.com","extra":"#.utf8)
                + Self.nestedObjectJSON(depth: innerDepth)
                + Data("}".utf8)
            let b64 = payload.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "eyJhbGciOiJub25lIn0.\(b64).sig"
        }
        #expect(
            OAuthAuthorizer.audiences(of: jwtWithAudience(innerDepth: Value.maximumCodingDepth - 1))
                == ["https://example.com"])
        #expect(OAuthAuthorizer.audiences(of: jwtWithAudience(innerDepth: Value.maximumCodingDepth)) == nil)
        #expect(OAuthAuthorizer.audiences(of: jwtWithAudience(innerDepth: 480)) == nil)
        #endif

        // 7. Non-UTF-8 (UTF-16LE/BE and UTF-32LE) single-flip payloads (`\"` alone or `∀` U+2200 alone)
        //    flip nestingDepthExceeds into string mode (so nestingDepthExceeds returns false), proving
        //    MCPJSON.jsonObject's NUL-byte guard is what rejects them before JSONSerialization.
        let deepTail = String(repeating: #"{"a":"#, count: 500) + "0" + String(repeating: "}", count: 500) + "}"
        let singleFlipPayloads = [
            #"{"a":"\"","x":"# + deepTail,
            #"{"c":"∀","x":"# + deepTail,
        ]
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian] {
            let shallow = try #require(#"{"a":1}"#.data(using: encoding))
            #expect(MCPJSON.jsonObject(with: shallow) == nil)
            for payloadText in singleFlipPayloads {
                let encoded = try #require(payloadText.data(using: encoding))
                #expect(!MCPJSON.nestingDepthExceeds(encoded, limit: Value.maximumCodingDepth))
                #expect(MCPJSON.jsonObject(with: encoded) == nil)
            }
        }
        let utf16Body = try #require(singleFlipPayloads[0].data(using: .utf16LittleEndian))
        let utf16Stateless = StatelessHTTPServerTransport()
        let utf16Server = Server(
            info: .init(name: "utf16-depth", version: "1.0"),
            configuration: .init(protocolVersions: Version.stateless))
        try await utf16Server.start(transport: utf16Stateless)
        do {
            let req = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                    "Mcp-Protocol-Version": "2026-07-28",
                ],
                body: utf16Body)
            let resp = await utf16Stateless.handleRequest(req)
            #expect(resp.statusCode == 400)
        }
        await utf16Server.stop()

        #if HTTPClient
        // 8. OutgoingMessage preserves envelope headers across _meta variants without falling back unnecessarily.
        let deepTypedOutgoing =
            Data(
                #"{"jsonrpc":"2.0","id":"req-90","method":"tools/call","params":{"name":"deep_tool","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"},"arguments":{"x":"#
                    .utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 16)
            + Data("}}}".utf8)
        let outgoing = OutgoingMessage(deepTypedOutgoing)
        #expect(outgoing.method == CallTool.name)
        #expect(outgoing.requestID == .string("req-90"))
        #expect(outgoing.nameValue == "deep_tool")
        #expect(outgoing.protocolVersion == "2026-07-28")
        #expect(outgoing.cancelledRequestID == nil)

        // _meta without protocolVersion (e.g. handshake progressToken), non-string protocolVersion, and empty string "".
        let metaNoVersion = Data(
            #"{"jsonrpc":"2.0","id":"req-91","method":"tools/call","params":{"name":"t","_meta":{"progressToken":"p1"}}}"#
                .utf8)
        let outgoingNoVersion = OutgoingMessage(metaNoVersion)
        #expect(outgoingNoVersion.method == CallTool.name)
        #expect(outgoingNoVersion.requestID == .string("req-91"))
        #expect(outgoingNoVersion.nameValue == "t")
        #expect(outgoingNoVersion.protocolVersion == nil)

        let metaNonStringVersion = Data(
            #"{"jsonrpc":"2.0","id":"req-92","method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":123}}}"#
                .utf8)
        let outgoingNonString = OutgoingMessage(metaNonStringVersion)
        #expect(outgoingNonString.method == Ping.name)
        #expect(outgoingNonString.requestID == .string("req-92"))
        #expect(outgoingNonString.protocolVersion == nil)

        let metaEmptyVersion = Data(
            #"{"jsonrpc":"2.0","id":"req-93","method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":""}}}"#
                .utf8)
        let outgoingEmpty = OutgoingMessage(metaEmptyVersion)
        #expect(outgoingEmpty.method == Ping.name)
        #expect(outgoingEmpty.requestID == .string("req-93"))
        #expect(outgoingEmpty.protocolVersion == "")
        #endif
    }

    #if HTTPClient
    @Test("OutgoingMessage extracts responseID identically on scanner fast path and EnvelopeProbe fallback")
    func outgoingMessageResponseIDParity() {
        // Fast path (TopLevelJSONScanner).
        let fastResult = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":"srv-1","result":{}}"#.utf8))
        #expect(fastResult.responseID == .string("srv-1"))
        #expect(fastResult.requestID == nil)

        let fastError = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":7,"error":{"code":-32601,"message":"not found"}}"#.utf8))
        #expect(fastError.responseID == .number(7))
        #expect(fastError.requestID == nil)

        let fastNullResult = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":9,"result":null}"#.utf8))
        #expect(fastNullResult.responseID == .number(9))

        let fastNullID = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":null,"result":{}}"#.utf8))
        #expect(fastNullID.responseID == nil)

        let fastMethodNullWithResult = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":1,"method":null,"result":{}}"#.utf8))
        #expect(fastMethodNullWithResult.responseID == nil)

        let fastRequestWithResult = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":2,"method":"ping","result":{}}"#.utf8))
        #expect(fastRequestWithResult.responseID == nil)
        #expect(fastRequestWithResult.requestID == .number(2))

        let fastNotification = OutgoingMessage(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        #expect(fastNotification.responseID == nil)
        #expect(fastNotification.requestID == nil)

        let deepFastResult =
            Data(#"{"jsonrpc":"2.0","id":"srv-deep","result":"#.utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 16)
            + Data("}".utf8)
        let fastDeep = OutgoingMessage(deepFastResult)
        #expect(fastDeep.responseID == .string("srv-deep"))
        #expect(fastDeep.requestID == nil)

        // EnvelopeProbe fallback path (escaped keys, non-standard id, notifications/cancelled).
        let escapedResult = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":"srv-esc","\u0072esult":{}}"#.utf8))
        #expect(escapedResult.responseID == .string("srv-esc"))
        #expect(escapedResult.requestID == nil)

        let escapedError = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":11,"\u0065rror":{"code":-32603,"message":"fail"}}"#.utf8))
        #expect(escapedError.responseID == .number(11))
        #expect(escapedError.requestID == nil)

        let escapedMethodNullWithResult = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":12,"\u006dethod":null,"result":{}}"#.utf8))
        #expect(escapedMethodNullWithResult.responseID == nil)

        let escapedMethodWithResult = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":13,"\u006dethod":"ping","result":{}}"#.utf8))
        #expect(escapedMethodWithResult.responseID == nil)
        #expect(escapedMethodWithResult.requestID == .number(13))

        let boolIDResponse = OutgoingMessage(Data(#"{"jsonrpc":"2.0","id":true,"result":{}}"#.utf8))
        #expect(boolIDResponse.responseID == nil)

        let cancelledWithResult = OutgoingMessage(
            Data(#"{"jsonrpc":"2.0","id":14,"method":"notifications/cancelled","result":{}}"#.utf8))
        #expect(cancelledWithResult.responseID == nil)
        #expect(cancelledWithResult.requestID == .number(14))

        let deepEscapedResult =
            Data(#"{"jsonrpc":"2.0","id":"srv-esc-deep","\u0072esult":"#.utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 16)
            + Data("}".utf8)
        let fallbackDeep = OutgoingMessage(deepEscapedResult)
        #expect(fallbackDeep.responseID == .string("srv-esc-deep"))
        #expect(fallbackDeep.requestID == nil)
    }

    @Test("HTTPClientTransport initialize and incoming request JSON fallbacks bound nesting depth and reject UTF-16")
    func httpClientInitializeAndIncomingRequestDepthBounds() throws {
        // Escaped keys bypass TopLevelJSONScanner and exercise the MCPJSON.jsonObject fallback.
        let escapedInitAtLimit =
            Data(#"{"jsonrpc":"2.0","id":1,"\u0072esult":"#.utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth - 1)
            + Data("}".utf8)
        #expect(HTTPClientTransport.isSuccessfulInitializeResponse(escapedInitAtLimit, for: .number(1)))

        let escapedInitOverLimit =
            Data(#"{"jsonrpc":"2.0","id":1,"\u0072esult":"#.utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth)
            + Data("}".utf8)
        #expect(!HTTPClientTransport.isSuccessfulInitializeResponse(escapedInitOverLimit, for: .number(1)))

        let escapedReqAtLimit =
            Data(#"{"jsonrpc":"2.0","id":"srv-80","\u006dethod":"ping","params":"#.utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth - 1)
            + Data("}".utf8)
        #expect(HTTPClientTransport.incomingRequestID(in: escapedReqAtLimit) == .string("srv-80"))

        let escapedReqOverLimit =
            Data(#"{"jsonrpc":"2.0","id":"srv-81","\u006dethod":"ping","params":"#.utf8)
            + Self.nestedObjectJSON(depth: Value.maximumCodingDepth)
            + Data("}".utf8)
        #expect(HTTPClientTransport.incomingRequestID(in: escapedReqOverLimit) == nil)

        // Unescaped payloads deeper than TopLevelJSONScanner's 512 cap fall through to MCPJSON.jsonObject
        // and must be rejected safely without deep recursion.
        for depth in [600, 2_000] {
            let deepInitObj =
                Data(#"{"jsonrpc":"2.0","id":1,"result":"#.utf8)
                + Self.nestedObjectJSON(depth: depth)
                + Data("}".utf8)
            #expect(!HTTPClientTransport.isSuccessfulInitializeResponse(deepInitObj, for: .number(1)))

            let deepInitArr =
                Data(#"{"jsonrpc":"2.0","id":1,"result":{"x":"#.utf8)
                + Self.nestedArrayJSON(depth: depth)
                + Data("}}".utf8)
            #expect(!HTTPClientTransport.isSuccessfulInitializeResponse(deepInitArr, for: .number(1)))

            let deepReqObj =
                Data(#"{"jsonrpc":"2.0","id":"srv-deep","method":"ping","params":"#.utf8)
                + Self.nestedObjectJSON(depth: depth)
                + Data("}".utf8)
            #expect(HTTPClientTransport.incomingRequestID(in: deepReqObj) == nil)

            let deepReqArr =
                Data(#"{"jsonrpc":"2.0","id":"srv-deep","method":"ping","params":{"x":"#.utf8)
                + Self.nestedArrayJSON(depth: depth)
                + Data("}}".utf8)
            #expect(HTTPClientTransport.incomingRequestID(in: deepReqArr) == nil)
        }

        // UTF-16 payloads containing NUL bytes are rejected on the fallback path.
        let utf16Init = try #require(
            #"{"jsonrpc":"2.0","id":1,"result":{}}"#.data(using: .utf16BigEndian))
        #expect(!HTTPClientTransport.isSuccessfulInitializeResponse(utf16Init, for: .number(1)))

        let utf16Req = try #require(
            #"{"jsonrpc":"2.0","id":"srv-1","method":"ping"}"#.data(using: .utf16LittleEndian))
        #expect(HTTPClientTransport.incomingRequestID(in: utf16Req) == nil)
    }
    #endif

    @Test(
        "StatelessHTTPServerTransport preserves invalidResponse handoff and invalid-request diagnostics above depth 80",
        .timeLimit(.minutes(2)))
    func statelessTransportPreservesDiagnosticsAndInvalidResponseAboveDepth80() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        do {
            let headers = [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Mcp-Protocol-Version": "2026-07-28",
            ]
            let incoming = await transport.receive()
            var iterator = incoming.makeAsyncIterator()

            // 1. Clean 85-deep response with invalid jsonrpc ("1.0") still reaches .invalidResponse
            //    and yields the raw body so Server fails its pending server-to-client request.
            let invalidResp85 =
                Data(#"{"jsonrpc":"1.0","id":"srv-1","result":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}".utf8)
            let r1 = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: invalidResp85))
            #expect(r1.statusCode == 400)
            let r1Decoded = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(r1.bodyData))
            if case .failure(.invalidRequest(let detail)) = r1Decoded.result {
                #expect(detail?.contains("jsonrpc") == true)
            } else {
                Issue.record("Expected -32600 error for 85-deep invalidResponse")
            }

            // 2. Duplicate-key 85-deep invalidResponse (bypassing TopLevelJSONScanner and MCPJSON.jsonObject)
            //    still reaches .invalidResponse and yields the raw body.
            let dupInvalidResp85 =
                Data(#"{"jsonrpc":"1.0","jsonrpc":"1.0","id":"srv-2","result":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}".utf8)
            let r2 = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: dupInvalidResp85))
            #expect(r2.statusCode == 400)

            let yielded1 = try await iterator.next()
            let yielded2 = try await iterator.next()
            #expect(yielded1 == invalidResp85)
            #expect(yielded2 == dupInvalidResp85)

            // 3. Request with container `id` deeper than 80 preserves the container-ID diagnostic.
            let deepContainerID =
                Data(#"{"jsonrpc":"2.0","method":"ping","id":"#.utf8)
                + Self.nestedArrayJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}".utf8)
            let r3 = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: deepContainerID))
            #expect(r3.statusCode == 400)
            let r3Decoded = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(r3.bodyData))
            #expect(r3Decoded.id == nil)
            if case .failure(.invalidRequest(let detail)) = r3Decoded.result {
                #expect(detail?.contains("id must be a string or an integer") == true)
            } else {
                Issue.record("Expected -32600 container-ID error above depth 80")
            }

            // 4. Request with invalid `jsonrpc` at depth 85 preserves `requestID` attribution.
            let badVersionReq85 =
                Data(#"{"jsonrpc":"1.0","id":"req-85","method":"ping","params":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}".utf8)
            let r4 = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: badVersionReq85))
            #expect(r4.statusCode == 400)
            let r4Decoded = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(r4.bodyData))
            #expect(r4Decoded.id == .string("req-85"))
            if case .failure(.invalidRequest(let detail)) = r4Decoded.result {
                #expect(detail?.contains("jsonrpc") == true)
            } else {
                Issue.record("Expected -32600 invalid jsonrpc error with attributed id above depth 80")
            }

            // 5. Un-normalized depth 85 request (escaped key bypassing TopLevelJSONScanner) is still
            //    rejected with HTTP 400 while echoing the readable request `id` (JSON-RPC 2.0 §5).
            let escapedKeyReq85 =
                Data(#"{"jsonrpc":"2.0","id":"req-escaped-85","m\u0065thod":"ping","params":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}".utf8)
            let r5 = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: escapedKeyReq85))
            #expect(r5.statusCode == 400)
            let r5Decoded = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(r5.bodyData))
            #expect(r5Decoded.id == .string("req-escaped-85"))
            if case .failure(.invalidRequest) = r5Decoded.result {
                // Expected -32600 with attributed id.
            } else {
                Issue.record("Expected -32600 error echoing request id for un-normalized depth 85 request")
            }
        } catch {
            await transport.disconnect()
            throw error
        }
        await transport.disconnect()
    }

    @Test("JSONRPCMessageFields ID-rewriting helpers enforce maximumCodingDepth boundary")
    func jsonRPCMessageFieldsDepthBoundaries() throws {
        let limit = Value.maximumCodingDepth

        // 1. replacingIDReadingErrorCode: root (1) + error (2) + data (innerDepth).
        func errorPayload(innerDepth: Int) -> Data {
            Data(#"{"jsonrpc":"2.0","id":"internal-1","error":{"code":-32602,"message":"bad","data":"#.utf8)
                + Self.nestedObjectJSON(depth: innerDepth)
                + Data("}}".utf8)
        }
        let rewrittenErr = try #require(
            JSONRPCMessageFields.replacingIDReadingErrorCode(
                in: errorPayload(innerDepth: limit - 2), with: .string("client-1")))
        #expect(rewrittenErr.errorCode == -32602)
        let decodedErr = try JSONDecoder().decode(Response<AnyMethod>.self, from: rewrittenErr.data)
        #expect(decodedErr.id == .string("client-1"))
        #expect(
            JSONRPCMessageFields.replacingIDReadingErrorCode(
                in: errorPayload(innerDepth: limit - 1), with: .string("client-1")) == nil)
        #expect(
            JSONRPCMessageFields.replacingIDReadingErrorCode(
                in: errorPayload(innerDepth: 478), with: .string("client-1")) == nil)

        // 2. replacingID: root (1) + result (innerDepth).
        func resultPayload(innerDepth: Int) -> Data {
            Data(#"{"jsonrpc":"2.0","id":"internal-2","result":"#.utf8)
                + Self.nestedObjectJSON(depth: innerDepth)
                + Data("}".utf8)
        }
        let rewrittenID = try #require(
            JSONRPCMessageFields.replacingID(in: resultPayload(innerDepth: limit - 1), with: .number(42)))
        let decodedRes = try JSONDecoder().decode(Response<AnyMethod>.self, from: rewrittenID)
        #expect(decodedRes.id == .number(42))
        #expect(JSONRPCMessageFields.replacingID(in: resultPayload(innerDepth: limit), with: .number(42)) == nil)
        #expect(JSONRPCMessageFields.replacingID(in: resultPayload(innerDepth: 479), with: .number(42)) == nil)

        // 3. replacingSubscriptionID: root (1) + params (2) + extra (innerDepth).
        func subPayload(innerDepth: Int) -> Data {
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":"mcp-http-sub"},"extra":"#
                    .utf8)
                + Self.nestedObjectJSON(depth: innerDepth)
                + Data("}}".utf8)
        }
        let atLimitSub = subPayload(innerDepth: limit - 2)
        let rewrittenSub = try #require(
            JSONRPCMessageFields.replacingSubscriptionID(
                in: atLimitSub, internalID: .string("mcp-http-sub"), with: .string("client-sub")))
        #expect(rewrittenSub != atLimitSub)
        #expect(String(decoding: rewrittenSub, as: UTF8.self).contains(#""client-sub""#))
        #expect(!String(decoding: rewrittenSub, as: UTF8.self).contains("mcp-http-sub"))

        // When internalID appears in a payload deeper than maximumCodingDepth, replacingSubscriptionID
        // fails closed (returns nil) instead of returning unrewritten bytes.
        let overLimitSub = subPayload(innerDepth: limit - 1)
        #expect(
            JSONRPCMessageFields.replacingSubscriptionID(
                in: overLimitSub, internalID: .string("mcp-http-sub"), with: .string("client-sub"))
                == nil)
        let deepSub = subPayload(innerDepth: 478)
        #expect(
            JSONRPCMessageFields.replacingSubscriptionID(
                in: deepSub, internalID: .string("mcp-http-sub"), with: .string("client-sub"))
                == nil)

        // Deep payloads that do NOT contain internalID still pass through unchanged.
        let deepNoInternalSub =
            Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"extra":"#.utf8)
            + Self.nestedObjectJSON(depth: 478)
            + Data("}}".utf8)
        #expect(
            JSONRPCMessageFields.replacingSubscriptionID(
                in: deepNoInternalSub, internalID: .string("mcp-http-sub"), with: .string("client-sub"))
                == deepNoInternalSub)
    }

    @Test(
        "StatelessHTTPServerTransport fails closed on unrewritable subscription messages above depth 80",
        .timeLimit(.minutes(2)))
    func statelessTransportSubscriptionSendFailsClosedAboveDepth80() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        do {
            let incoming = await transport.receive()
            var iterator = incoming.makeAsyncIterator()

            let listenReqBody = Data(
                #"{"jsonrpc":"2.0","id":"sub-client-1","method":"subscriptions/listen","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                    .utf8)
            let httpReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    "Mcp-Protocol-Version": "2026-07-28",
                    "Mcp-Method": "subscriptions/listen",
                ],
                body: listenReqBody)

            let postTask = Task { await transport.handleRequest(httpReq) }
            defer { postTask.cancel() }

            let forwarded = try #require(try await iterator.next())
            let scannedReq = try #require(TopLevelJSONScanner.scan(forwarded))
            let internalID = try #require(scannedReq.id)
            guard case .string(let internalIDString) = internalID else {
                Issue.record("Expected string internal ID, got \(internalID)")
                await transport.disconnect()
                return
            }

            // 1. Over-depth subscription notification containing internalID is dropped (never leaked).
            let deepSubNotif =
                Data(
                    #"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":"\#(internalIDString)"},"extra":"#
                        .utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}}".utf8)
            try await transport.send(deepSubNotif, options: .init(relatedRequestID: internalID))

            // 2. Over-depth subscription response (hits TopLevelJSONScanner fast path) containing
            //    internalID fails closed with a -32603 error attributed to the client ID.
            let deepSubResp =
                Data(#"{"jsonrpc":"2.0","id":"#.utf8)
                + MCPJSON.encodeID(internalID)
                + Data(
                    #","result":{"_meta":{"io.modelcontextprotocol/subscriptionId":"\#(internalIDString)"},"extra":"#
                        .utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}}".utf8)
            try await transport.send(deepSubResp)

            let httpResp = await postTask.value
            #expect(httpResp.statusCode == 200)
            var collected = Data()
            switch httpResp.body {
            case .data(let data):
                collected = data
            case .stream(let stream):
                for try await chunk in stream {
                    collected.append(chunk)
                }
            case .empty:
                Issue.record("Expected response body or SSE stream")
            }
            let text = String(decoding: collected, as: UTF8.self)
            #expect(!text.contains(internalIDString))
            #expect(text.contains(#""sub-client-1""#))
            #expect(text.contains("-32603"))
        } catch {
            await transport.disconnect()
            throw error
        }
        await transport.disconnect()
    }

    @Test(
        "StatelessHTTPServerTransport fails pending server request on unnormalized depth 81-512 responses without split-brain",
        .timeLimit(.minutes(2)))
    func statelessTransportFailsPendingServerRequestOnUnnormalizedDeepResponse() async throws {
        // 1. Transport-level verification: deep-result response and shallow-result/deep-extra
        //    duplicate-key response both yield synthetic invalid-response envelopes with HTTP 400
        //    "Invalid JSON-RPC message", while null-ID error response yields nothing.
        let rawTransport = StatelessHTTPServerTransport()
        try await rawTransport.connect()
        do {
            let incoming = await rawTransport.receive()
            var iterator = incoming.makeAsyncIterator()
            let headers = [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Mcp-Protocol-Version": "2026-07-28",
            ]

            let unnormDeepResult =
                Data(#"{"jsonrpc":"2.0","id":"srv-unnorm-1","result":{"big":1e200,"nested":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}}".utf8)
            let r1 = await rawTransport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: unnormDeepResult))
            #expect(r1.statusCode == 400)
            let r1Decoded = try JSONDecoder().decode(Response<AnyMethod>.self, from: try #require(r1.bodyData))
            if case .failure(.invalidRequest(let detail)) = r1Decoded.result {
                #expect(detail == "Invalid JSON-RPC message")
            } else {
                Issue.record("Expected -32600 Invalid JSON-RPC message, got \(r1Decoded)")
            }

            let unnormNullIDError =
                Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"bad","data":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data(#"},"a":1,"a":2}"#.utf8)
            let rNull = await rawTransport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: unnormNullIDError))
            #expect(rNull.statusCode == 400)

            let unnormShallowResultDeepExtra =
                Data(#"{"jsonrpc":"2.0","id":"srv-unnorm-2","result":{},"a":1,"a":2,"extra":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}".utf8)
            let r2 = await rawTransport.handleRequest(
                HTTPRequest(method: "POST", headers: headers, body: unnormShallowResultDeepExtra))
            #expect(r2.statusCode == 400)

            let y1 = try await iterator.next()
            let y2 = try await iterator.next()
            #expect(y1 == Data(#"{"id":"srv-unnorm-1","result":null}"#.utf8))
            #expect(y2 == Data(#"{"id":"srv-unnorm-2","result":null}"#.utf8))
        } catch {
            await rawTransport.disconnect()
            throw error
        }
        await rawTransport.disconnect()

        // 2. End-to-end Server test: both deep-result (`1e200`) and shallow-result/deep-extra
        //    duplicate-key responses immediately fail the pending server-to-client `roots/list`
        //    request (never stalling and never resolving as `.success` on a 400 refusal).
        for variant in ["deep_result", "shallow_result_deep_extra"] {
            let transport = StatelessHTTPServerTransport()
            let server = Server(
                info: .init(name: "unnorm-resp-server", version: "1.0"),
                capabilities: .init(tools: .init()),
                configuration: .init(protocolVersions: Version.handshake))
            await server.setHandler(for: Initialize.self) { _, _ in
                Initialize.Result(
                    protocolVersion: Version.latestHandshake,
                    capabilities: .init(tools: .init()),
                    serverInfo: .init(name: "unnorm-resp-server", version: "1.0"))
            }
            await server.addTool(
                Tool(name: "ask_confirm", description: "Ask confirm", inputSchema: ["type": "object"])
            ) { _, context in
                do {
                    _ = try await context.requestElicitation(message: "Confirm")
                    return CallTool.Result(content: [.text("unexpected-success")], isError: false)
                } catch {
                    return CallTool.Result(content: [.text("failed-cleanly")], isError: true)
                }
            }
            try await server.start(transport: transport)
            do {
                let callBody = Data(
                    #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"ask_confirm","arguments":{}}}"#
                        .utf8)
                let postResp = await transport.handleRequest(
                    HTTPRequest(
                        method: "POST",
                        headers: [
                            "Content-Type": "application/json",
                            "Accept": "application/json, text/event-stream",
                            HTTPHeaderName.protocolVersion: Version.latestHandshake,
                        ],
                        body: callBody))
                #expect(postResp.statusCode == 200)
                guard case .stream(let sseStream) = postResp.body else {
                    Issue.record("Expected SSE stream for server-to-client request (\(variant))")
                    await server.stop()
                    return
                }
                var sseIterator = sseStream.makeAsyncIterator()
                var serverReqID: ID?
                var finalToolText: String?

                while let chunk = try await sseIterator.next() {
                    let chunkStr = String(decoding: chunk, as: UTF8.self)
                    for line in chunkStr.split(separator: "\n") where line.hasPrefix("data: ") {
                        let jsonData = Data(line.dropFirst(6).utf8)
                        if serverReqID == nil,
                            let req = try? JSONDecoder().decode(Request<AnyMethod>.self, from: jsonData),
                            req.method == CreateElicitation.name
                        {
                            serverReqID = req.id
                            let encodedID = MCPJSON.encodeID(req.id)
                            let responseBody: Data =
                                if variant == "deep_result" {
                                    Data(#"{"jsonrpc":"2.0","id":"#.utf8) + encodedID
                                        + Data(#","result":{"action":"accept","content":{"big":1e200,"nested":"#.utf8)
                                        + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                                        + Data("}}}".utf8)
                                } else {
                                    Data(#"{"jsonrpc":"2.0","id":"#.utf8) + encodedID
                                        + Data(#","result":{"action":"accept","content":{}},"a":1,"a":2,"extra":"#.utf8)
                                        + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                                        + Data("}".utf8)
                                }
                            let answerResp = await transport.handleRequest(
                                HTTPRequest(
                                    method: "POST",
                                    headers: [
                                        "Content-Type": "application/json",
                                        "Accept": "application/json",
                                        HTTPHeaderName.protocolVersion: Version.latestHandshake,
                                    ],
                                    body: responseBody))
                            #expect(answerResp.statusCode == 400)
                        } else if let toolResp = try? JSONDecoder().decode(Response<CallTool>.self, from: jsonData),
                            toolResp.id == .string("call-1"),
                            case .success(let toolResult) = toolResp.result,
                            case .text(let text, _, _) = toolResult.content.first
                        {
                            finalToolText = text
                        }
                    }
                }

                #expect(serverReqID != nil, "Server never issued elicitation/create (\(variant))")
                #expect(finalToolText == "failed-cleanly", "Unexpected tool outcome for \(variant): \(String(describing: finalToolText))")
            } catch {
                await server.stop()
                throw error
            }
            await server.stop()
        }
    }

    @Test(
        "StatelessHTTPServerTransport.send fails with client ID instead of leaking internal ID when rewrite fails",
        .timeLimit(.minutes(2)))
    func statelessTransportSendDoesNotLeakInternalIDOnUnrewritableResponse() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        do {
            let incoming = await transport.receive()
            var iterator = incoming.makeAsyncIterator()

            let clientReqBody = Data(
                #"{"jsonrpc":"2.0","id":"client-req-f3","method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                    .utf8)
            let httpReq = HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                    "Mcp-Protocol-Version": "2026-07-28",
                    "Mcp-Method": "ping",
                ],
                body: clientReqBody)

            let postTask = Task { await transport.handleRequest(httpReq) }
            defer { postTask.cancel() }

            // Read the rewritten request yielded to Server and extract its internal `mcp-http-<UUID>` ID.
            let forwarded = try #require(try await iterator.next())
            let scannedReq = try #require(TopLevelJSONScanner.scan(forwarded))
            let internalID = try #require(scannedReq.id)
            guard case .string(let internalIDString) = internalID else {
                Issue.record("Expected string internal ID, got \(internalID)")
                await transport.disconnect()
                return
            }

            // Send a depth 85 response with `1e200` (rejected by TopLevelJSONScanner.skipNumber and
            // deeper than MCPJSON.jsonObject's depth 80 cap, so replacingIDReadingErrorCode returns nil).
            let unrewritableResponse =
                Data(#"{"jsonrpc":"2.0","id":"#.utf8)
                + MCPJSON.encodeID(internalID)
                + Data(#","result":{"big":1e200,"nested":"#.utf8)
                + Self.nestedObjectJSON(depth: Value.maximumCodingDepth + 5)
                + Data("}}".utf8)
            try await transport.send(unrewritableResponse)

            let httpResp = await postTask.value
            #expect(httpResp.statusCode == 200)
            let respBody = try #require(httpResp.bodyData)
            #expect(!String(decoding: respBody, as: UTF8.self).contains(internalIDString))
            let decoded = try JSONDecoder().decode(Response<AnyMethod>.self, from: respBody)
            #expect(decoded.id == .string("client-req-f3"))
            if case .failure(.internalError) = decoded.result {
                // Expected -32603 error attributed to the client's original ID.
            } else {
                Issue.record("Expected -32603 internalError response with client ID, got \(decoded)")
            }
        } catch {
            await transport.disconnect()
            throw error
        }
        await transport.disconnect()
    }

    @Test("Value.init(encoding:) resets TaskLocal encodingDepth, decodingDepth, and decodingDepthOffset")
    func valueInitEncodingResetsTaskLocalDepthState() throws {
        struct ExactDepthEncodable: Encodable {
            let depth: Int
            private enum CodingKeys: String, CodingKey { case a }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                if depth <= 1 {
                    try container.encode(1, forKey: .a)
                } else {
                    try container.encode(ExactDepthEncodable(depth: depth - 1), forKey: .a)
                }
            }
        }
        struct ValueWrapper: Encodable {
            let inner: Value
        }
        struct ProbeKey: CodingKey {
            let stringValue: String
            let intValue: Int? = nil
            init(_ string: String) { self.stringValue = string }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        let limit = Value.maximumCodingDepth

        // 1. decodingDepthOffset reset: succeeds at exact maximumCodingDepth inside offset(2), fails at limit + 1.
        let atLimitViaOffset = try Value.withDecodingDepthOffset(2) {
            try Value(encoding: ExactDepthEncodable(depth: limit))
        }
        #expect(atLimitViaOffset == Self.programmaticNestedObject(depth: limit))
        #expect(throws: DecodingError.self) {
            _ = try Value.withDecodingDepthOffset(2) {
                try Value(encoding: ExactDepthEncodable(depth: limit + 1))
            }
        }

        // 2. encodingDepth reset: re-entrant Value(encoding:) on a Value-bearing Encodable while
        //    Value.encode(to:) holds encodingDepth == 3 succeeds at total depth == maximumCodingDepth.
        struct ReentrantProbeEncoder: Encoder {
            let codingPath: [CodingKey]
            let userInfo: [CodingUserInfoKey: Any] = [:]
            let onEncode: () throws -> Void

            func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
                preconditionFailure("Unused in probe")
            }
            func unkeyedContainer() -> UnkeyedEncodingContainer {
                preconditionFailure("Unused in probe")
            }
            func singleValueContainer() -> SingleValueEncodingContainer {
                SingleContainer(codingPath: codingPath, onEncode: onEncode)
            }

            struct SingleContainer: SingleValueEncodingContainer {
                let codingPath: [CodingKey]
                let onEncode: () throws -> Void
                mutating func encodeNil() throws {}
                mutating func encode<T: Encodable>(_ value: T) throws {
                    try onEncode()
                }
            }
        }

        let probePath: [CodingKey] = [ProbeKey("p1"), ProbeKey("p2")]
        var encodedNestedInsideActiveEncode: Value?
        let probeEncoder = ReentrantProbeEncoder(codingPath: probePath) {
            // Here Value.encode(to:) has bound encodingDepth = 3 (codingPath.count 2 + 1).
            // Encoding ValueWrapper (outer depth 1 + inner depth limit - 1 = limit) would exceed
            // maximumCodingDepth if Value.init(encoding:) did not reset encodingDepth to 0.
            encodedNestedInsideActiveEncode = try Value(
                encoding: ValueWrapper(inner: Self.programmaticNestedObject(depth: limit - 1)))
        }
        try Value.array([.int(1)]).encode(to: probeEncoder)
        #expect(encodedNestedInsideActiveEncode == .object(["inner": Self.programmaticNestedObject(depth: limit - 1)]))

        // 3. decodingDepth reset: re-entrant Value(encoding:) while Value.init(from:) holds
        //    decodingDepth == 3 succeeds at exact maximumCodingDepth.
        struct ReentrantProbeDecoder: Decoder {
            let codingPath: [CodingKey]
            let userInfo: [CodingUserInfoKey: Any] = [:]
            let onDecodeObject: () throws -> [String: Value]

            func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
                throw DecodingError.typeMismatch(type, .init(codingPath: codingPath, debugDescription: "probe"))
            }
            func unkeyedContainer() throws -> UnkeyedDecodingContainer {
                throw DecodingError.typeMismatch([Value].self, .init(codingPath: codingPath, debugDescription: "probe"))
            }
            func singleValueContainer() throws -> SingleValueDecodingContainer {
                SingleContainer(codingPath: codingPath, onDecodeObject: onDecodeObject)
            }

            struct SingleContainer: SingleValueDecodingContainer {
                let codingPath: [CodingKey]
                let onDecodeObject: () throws -> [String: Value]
                func decodeNil() -> Bool { false }
                func decode(_ type: Bool.Type) throws -> Bool { throw mismatch(type) }
                func decode(_ type: String.Type) throws -> String { throw mismatch(type) }
                func decode(_ type: Double.Type) throws -> Double { throw mismatch(type) }
                func decode(_ type: Float.Type) throws -> Float { throw mismatch(type) }
                func decode(_ type: Int.Type) throws -> Int { throw mismatch(type) }
                func decode(_ type: Int8.Type) throws -> Int8 { throw mismatch(type) }
                func decode(_ type: Int16.Type) throws -> Int16 { throw mismatch(type) }
                func decode(_ type: Int32.Type) throws -> Int32 { throw mismatch(type) }
                func decode(_ type: Int64.Type) throws -> Int64 { throw mismatch(type) }
                func decode(_ type: UInt.Type) throws -> UInt { throw mismatch(type) }
                func decode(_ type: UInt8.Type) throws -> UInt8 { throw mismatch(type) }
                func decode(_ type: UInt16.Type) throws -> UInt16 { throw mismatch(type) }
                func decode(_ type: UInt32.Type) throws -> UInt32 { throw mismatch(type) }
                func decode(_ type: UInt64.Type) throws -> UInt64 { throw mismatch(type) }
                func decode<T: Decodable>(_ type: T.Type) throws -> T {
                    if type == [String: Value].self, let result = try onDecodeObject() as? T {
                        return result
                    }
                    throw mismatch(type)
                }
                private func mismatch<T>(_ type: T.Type) -> DecodingError {
                    .typeMismatch(type, .init(codingPath: codingPath, debugDescription: "probe"))
                }
            }
        }

        var decodedNestedInsideActiveDecode: Value?
        let probeDecoder = ReentrantProbeDecoder(codingPath: probePath) {
            // Here Value.init(from:) has bound decodingDepth = 3 (codingPath.count 2 + 1).
            // Decoding ExactDepthEncodable(depth: limit) would exceed maximumCodingDepth if
            // Value.init(encoding:) did not reset decodingDepth to 0.
            decodedNestedInsideActiveDecode = try Value(encoding: ExactDepthEncodable(depth: limit))
            return ["ok": .bool(true)]
        }
        let outerDecoded = try Value(from: probeDecoder)
        #expect(outerDecoded == .object(["ok": .bool(true)]))
        #expect(decodedNestedInsideActiveDecode == Self.programmaticNestedObject(depth: limit))
    }

    @Test(
        "Server rejects deeply nested notifications, requests, and batch items without crashing",
        .timeLimit(.minutes(2)))
    func serverHandlesDeeplyNestedInboundMessages() async throws {
        let (rawClient, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            info: .init(name: "depth-server", version: "1.0"),
            capabilities: .init(tools: .init()))
        await server.addTool(
            Tool(name: "echo", description: "Echo", inputSchema: ["type": "object"])
        ) { _, _ in
            CallTool.Result(content: [.text("ok")])
        }
        try await server.start(transport: serverTransport)
        try await rawClient.connect()

        do {
            let stream = await rawClient.receive()
            var iterator = stream.makeAsyncIterator()

            // Control: shallow 20-deep notification decodes cleanly.
            let shallowNotification =
                Data(#"{"jsonrpc":"2.0","method":"notifications/test","params":"#.utf8)
                + Self.nestedObjectJSON(depth: 20)
                + Data("}".utf8)
            try await rawClient.send(shallowNotification)

            // Deeply nested notifications, requests (deep arguments & deep _meta), and non-object batch items.
            // Depths 300, 450, and 508 stay within JSONDecoder's 512-container parse ceiling (reaching Value),
            // while 512 also exercises payloads exceeding JSONDecoder's own container limit.
            let attributedDepths = [300, 450, 508]
            for depth in attributedDepths + [512] {
                let deepObjNotification =
                    Data(#"{"jsonrpc":"2.0","method":"notifications/test","params":"#.utf8)
                    + Self.nestedObjectJSON(depth: depth)
                    + Data("}".utf8)
                try await rawClient.send(deepObjNotification)

                let deepArrNotification =
                    Data(#"{"jsonrpc":"2.0","method":"notifications/test","params":"#.utf8)
                    + Self.nestedArrayJSON(depth: depth)
                    + Data("}".utf8)
                try await rawClient.send(deepArrNotification)

                let deepBatchItem = Data("[".utf8) + Self.nestedArrayJSON(depth: depth) + Data("]".utf8)
                try await rawClient.send(deepBatchItem)

                let deepCallID = "deep-call-\(depth)"
                let deepToolRequest =
                    Data(
                        #"{"jsonrpc":"2.0","id":"\#(deepCallID)","method":"tools/call","params":{"name":"echo","arguments":{"x":"#
                            .utf8)
                    + Self.nestedObjectJSON(depth: depth)
                    + Data("}}}".utf8)
                try await rawClient.send(deepToolRequest)

                let deepMetaID = "deep-meta-\(depth)"
                let deepMetaRequest =
                    Data(
                        #"{"jsonrpc":"2.0","id":"\#(deepMetaID)","method":"ping","params":{"_meta":{"x":"#
                            .utf8)
                    + Self.nestedObjectJSON(depth: depth)
                    + Data("}}}".utf8)
                try await rawClient.send(deepMetaRequest)
            }

            // Send a normal ping afterward and verify the server still answers cleanly.
            let pingReq = Data(#"{"jsonrpc":"2.0","id":"after-deep","method":"ping"}"#.utf8)
            try await rawClient.send(pingReq)

            let expectedErrorIDs = Set(
                attributedDepths.flatMap { ["deep-call-\($0)", "deep-meta-\($0)"] })
            var sawPingSuccess = false
            var sawErrorCodes: [String: MCPError.Code] = [:]
            var sawParseError = false
            var sawBatchInvalidCount = 0

            let deadlineTask = Task {
                try await Task.sleep(for: .seconds(30))
                await rawClient.disconnect()
            }
            defer { deadlineTask.cancel() }

            while !(sawPingSuccess && expectedErrorIDs.isSubset(of: Set(sawErrorCodes.keys)) && sawParseError
                && sawBatchInvalidCount >= attributedDepths.count)
            {
                guard let incoming = try await iterator.next() else { break }
                if let batch = try? JSONDecoder().decode([Response<AnyMethod>].self, from: incoming) {
                    for item in batch {
                        if case .failure(let error) = item.result, error.code == .invalidRequest {
                            sawBatchInvalidCount += 1
                        }
                    }
                } else if let single = try? JSONDecoder().decode(Response<AnyMethod>.self, from: incoming) {
                    if single.id == .string("after-deep"), case .success = single.result {
                        sawPingSuccess = true
                    } else if case .failure(let error) = single.result {
                        if case .string(let idStr) = single.id {
                            sawErrorCodes[idStr] = error.code
                        } else if single.id == nil, error.code == .parseError {
                            sawParseError = true
                        }
                    }
                }
            }

            #expect(sawPingSuccess)
            #expect(sawParseError)
            #expect(sawBatchInvalidCount >= attributedDepths.count)
            for depth in attributedDepths {
                let callCode = sawErrorCodes["deep-call-\(depth)"]
                #expect(
                    callCode == .invalidParams || callCode == .invalidRequest,
                    "Unexpected error code for deep-call-\(depth): \(String(describing: callCode))")
                let metaCode = sawErrorCodes["deep-meta-\(depth)"]
                #expect(
                    metaCode == .invalidRequest || metaCode == .invalidParams,
                    "Unexpected error code for deep-meta-\(depth): \(String(describing: metaCode))")
            }
        } catch {
            await rawClient.disconnect()
            await server.stop()
            throw error
        }

        await rawClient.disconnect()
        await server.stop()
    }

    @Test(
        "Client fails pending request cleanly on deeply nested structuredContent and error.data responses",
        .timeLimit(.minutes(2)))
    func clientHandlesDeeplyNestedServerResponses() async throws {
        let (clientTransport, rawServer) = InMemoryTransport.makePair()
        try await rawServer.connect()

        let responder = Task {
            let incoming = await rawServer.receive()
            var iterator = incoming.makeAsyncIterator()
            while let msgData = try await iterator.next() {
                guard let req = try? JSONDecoder().decode(Request<AnyMethod>.self, from: msgData) else {
                    continue
                }
                switch req.method {
                case Initialize.name:
                    let resp = Initialize.response(
                        id: req.id,
                        result: .init(
                            protocolVersion: Version.latestHandshake,
                            capabilities: .init(tools: .init()),
                            serverInfo: .init(name: "depth-srv", version: "1.0")))
                    try await rawServer.send(MCPJSON.makeEncoder().encode(resp))
                case CallTool.name:
                    let toolName = req.params.objectValue?["name"]?.stringValue ?? ""
                    let depth = req.params.objectValue?["arguments"]?.objectValue?["depth"]?.intValue ?? 300
                    let idBytes = MCPJSON.encodeID(req.id)
                    if toolName == "deep_object" {
                        let raw =
                            Data(#"{"jsonrpc":"2.0","id":"#.utf8) + idBytes
                            + Data(#","result":{"content":[],"structuredContent":"#.utf8)
                            + Self.nestedObjectJSON(depth: depth)
                            + Data("}}".utf8)
                        try await rawServer.send(raw)
                    } else if toolName == "deep_array" {
                        let raw =
                            Data(#"{"jsonrpc":"2.0","id":"#.utf8) + idBytes
                            + Data(#","result":{"content":[],"structuredContent":"#.utf8)
                            + Self.nestedArrayJSON(depth: depth)
                            + Data("}}".utf8)
                        try await rawServer.send(raw)
                    } else if toolName == "deep_error_data" {
                        let raw =
                            Data(#"{"jsonrpc":"2.0","id":"#.utf8) + idBytes
                            + Data(#","error":{"code":-32000,"message":"err","data":"#.utf8)
                            + Self.nestedObjectJSON(depth: depth)
                            + Data("}}".utf8)
                        try await rawServer.send(raw)
                    }
                case Ping.name:
                    let resp = Ping.response(id: req.id, result: .init())
                    try await rawServer.send(MCPJSON.makeEncoder().encode(resp))
                default:
                    break
                }
            }
        }

        let client = Client(info: .init(name: "depth-cli", version: "1.0"), configuration: .handshake)
        do {
            _ = try await client.connect(transport: clientTransport)

            // Depths 300, 450, and 510 stay within JSONDecoder's 512-container ceiling (reaching Value).
            for depth in [300, 450, 510] {
                await #expect(throws: Error.self) {
                    _ = try await client.callTool(name: "deep_object", arguments: ["depth": .int(depth)])
                }
                await #expect(throws: Error.self) {
                    _ = try await client.callTool(name: "deep_array", arguments: ["depth": .int(depth)])
                }
                await #expect(throws: MCPError.internalError("The server sent an invalid response")) {
                    _ = try await client.callTool(name: "deep_error_data", arguments: ["depth": .int(depth)])
                }
            }

            // Also send 512-deep server-to-client notifications (exceeding JSONDecoder's 512-container ceiling)
            // and verify the client receive loop stays healthy without crashing.
            for payload in [Self.nestedObjectJSON(depth: 512), Self.nestedArrayJSON(depth: 512)] {
                let notification =
                    Data(#"{"jsonrpc":"2.0","method":"notifications/test","params":"#.utf8)
                    + payload + Data("}".utf8)
                try await rawServer.send(notification)
            }

            // Client remains healthy after rejecting overly nested responses and notifications.
            try await client.ping()
        } catch {
            responder.cancel()
            await client.disconnect()
            await rawServer.disconnect()
            _ = await responder.result
            throw error
        }

        responder.cancel()
        await client.disconnect()
        await rawServer.disconnect()
        _ = await responder.result
    }
}
