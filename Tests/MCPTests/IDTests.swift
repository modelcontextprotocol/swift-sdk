import Testing

import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import class Foundation.NSString
import struct Foundation.UUID

@testable import MCP

@Suite("ID Tests")
struct IDTests {
    @Test("String ID initialization and encoding")
    func testStringID() throws {
        let id: ID = "test-id"
        #expect(id.description == "test-id")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(id)
        let decoded = try decoder.decode(ID.self, from: data)
        #expect(decoded == id)
    }

    @Test("Number ID initialization and encoding")
    func testNumberID() throws {
        let id: ID = 42
        #expect(id.description == "42")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(id)
        let decoded = try decoder.decode(ID.self, from: data)
        #expect(decoded == id)
    }

    @Test("Random ID generation")
    func testRandomID() throws {
        let id1 = ID.random
        let id2 = ID.random
        #expect(id1 != id2, "Random IDs should be unique")

        if case .string(let str) = id1 {
            #expect(!str.isEmpty)
            // Verify it's a valid UUID string
            #expect(UUID(uuidString: str) != nil)
        } else {
            #expect(Bool(false), "Random ID should be string type")
        }
    }

    /// Strings that Swift `String` equality treats as equal, but whose
    /// Unicode scalars differ: different JSON-RPC ids.
    static let canonicallyEquivalentPairs: [(String, String)] = [
        ("\u{E9}", "e\u{301}"),
        ("K", "\u{212A}"),
        ("\u{C5}", "\u{212B}"),
        ("req-\u{C5}", "req-A\u{30A}"),
    ]

    @Test("String ids with different scalars are different ids, also when canonically equivalent")
    func canonicallyEquivalentStringsDiffer() {
        for (first, second) in Self.canonicallyEquivalentPairs {
            #expect(first == second, "the pair must be canonically equivalent")
            #expect(ID.string(first) != ID.string(second))
            #expect(Set([ID.string(first), ID.string(second)]).count == 2)
            // By assignment: a literal with keys that are equal traps.
            var routes: [ID: String] = [:]
            routes[.string(first)] = "first"
            routes[.string(second)] = "second"
            #expect(routes.count == 2)
            #expect(routes[.string(first)] == "first")
            #expect(routes[.string(second)] == "second")
        }
    }

    @Test("Equal ids hash alike; a string and a number with the same text differ")
    func equalIDsHashAlike() {
        let spelled = ID.string("e\u{301}")
        let built = ID.string(String(decoding: Array("e\u{301}".utf16), as: UTF16.self))
        #expect(spelled == built)
        #expect(spelled.hashValue == built.hashValue)
        #expect(ID.string("1") != ID.number(1))
        #expect(Set([ID.string("1"), ID.number(1)]).count == 2)
        #expect(ID.number(7) == 7)
        #expect(ID.number(7).hashValue == ID.number(7).hashValue)
    }

    #if canImport(ObjectiveC)
        @Test("A string bridged from NSString hashes like a native one")
        func bridgedStringHashesAlike() {
            let native = "r\u{E9}q-\u{212A}"
            let bridged = NSString(string: native) as String
            #expect(ID.string(native) == ID.string(bridged))
            #expect(ID.string(native).hashValue == ID.string(bridged).hashValue)
        }
    #endif

    @Test("Decoding keeps an id's scalars")
    func decodingKeepsScalars() throws {
        let decomposed = try JSONDecoder().decode(ID.self, from: Data(#""e\u0301""#.utf8))
        #expect(decomposed == .string("e\u{301}"))
        #expect(decomposed != .string("\u{E9}"))
        // Compared as bytes: `String` equality would accept "\u{E9}" too.
        #expect(try JSONEncoder().encode(decomposed) == Data("\"e\u{301}\"".utf8))
    }

    @Test("ExactString and exactValue(forKey:) match the same scalars only")
    func exactStrings() {
        for (first, second) in Self.canonicallyEquivalentPairs {
            #expect(first.isExactly(first))
            #expect(!first.isExactly(second))
            #expect(ExactString(first) != ExactString(second))
            #expect(Set([ExactString(first), ExactString(second)]).count == 2)
            #expect(ExactString(first) == ExactString(String(decoding: Array(first.utf16), as: UTF16.self)))
            let stored = [first: "value"]
            #expect(stored.exactValue(forKey: first) == "value")
            #expect(stored.exactValue(forKey: second) == nil)
        }
        #expect(!"ab".isExactly("abc"))
    }

    @Test("Null and non-string/non-number JSON values do not decode as ID")
    func nullAndInvalidTypesThrow() {
        let invalidInputs = ["null", "true", "false", "{}", "[]", "1.5"]
        let decoder = JSONDecoder()
        for json in invalidInputs {
            #expect(throws: DecodingError.self) {
                _ = try decoder.decode(ID.self, from: Data(json.utf8))
            }
        }
    }
}
