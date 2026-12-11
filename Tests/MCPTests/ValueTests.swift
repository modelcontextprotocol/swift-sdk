import Testing

import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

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
}
