import Testing

import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

@testable import MCP

@Suite("Response Tests")
struct ResponseTests {
    struct TestMethod: Method {
        struct Parameters: Codable, Hashable, Sendable {
            let value: String
        }
        struct Result: Codable, Hashable, Sendable {
            let success: Bool
        }
        static let name = "test.method"
    }

    struct EmptyMethod: Method {
        static let name = "empty.method"
    }

    @Test("Success response initialization and encoding")
    func testSuccessResponse() throws {
        let id: ID = "test-id"
        let result = TestMethod.Result(success: true)
        let response = Response<TestMethod>(id: id, result: result)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(response)
        let decoded = try decoder.decode(Response<TestMethod>.self, from: data)

        if case .success(let decodedResult) = decoded.result {
            #expect(decodedResult.success == true)
        } else {
            #expect(Bool(false), "Expected success result")
        }
    }

    @Test("Error response initialization and encoding")
    func testErrorResponse() throws {
        let id: ID = "test-id"
        let error = MCPError.parseError(nil)
        let response = Response<TestMethod>(id: id, error: error)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(response)
        let decoded = try decoder.decode(Response<TestMethod>.self, from: data)

        if case .failure(let decodedError) = decoded.result {
            #expect(decodedError.code == -32700)
            #expect(decodedError == .parseError(nil))
            #expect(decodedError.localizedDescription == "Parse error: Invalid JSON")
        } else {
            #expect(Bool(false), "Expected error result")
        }
    }

    @Test("Error response with detail")
    func testErrorResponseWithDetail() throws {
        let id: ID = "test-id"
        let error = MCPError.parseError("Invalid syntax")
        let response = Response<TestMethod>(id: id, error: error)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(response)
        let decoded = try decoder.decode(Response<TestMethod>.self, from: data)

        if case .failure(let decodedError) = decoded.result {
            #expect(decodedError.code == -32700)
            #expect(
                decodedError.localizedDescription
                    == "Parse error: Invalid JSON: Invalid syntax")
        } else {
            #expect(Bool(false), "Expected error result")
        }
    }

    @Test("Empty result response encoding")
    func testEmptyResultResponseEncoding() throws {
        let response = EmptyMethod.response(id: "test-id")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(response)

        // Verify we can decode it back
        let decoded = try decoder.decode(Response<EmptyMethod>.self, from: data)
        #expect(decoded.id == response.id)
    }

    @Test("Empty result response decoding")
    func testEmptyResultResponseDecoding() throws {
        // Create a minimal JSON string
        let jsonString = """
            {"jsonrpc":"2.0","id":"test-id","result":{}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Response<EmptyMethod>.self, from: data)

        #expect(decoded.id == "test-id")
        if case .success = decoded.result {
            // Success
        } else {
            #expect(Bool(false), "Expected success result")
        }
    }

    /// The coding path of the error that decoding `json` as `Response<M>` throws.
    private func failurePath<M: Method>(_ type: M.Type, _ json: String) -> [String]? {
        do {
            _ = try JSONDecoder().decode(Response<M>.self, from: json.data(using: .utf8)!)
            return nil
        } catch let error as DecodingError {
            switch error {
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
                return context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
            case .keyNotFound(let key, let context):
                return (context.codingPath + [key]).map { $0.intValue.map(String.init) ?? $0.stringValue }
            @unknown default:
                return []
            }
        } catch {
            return []
        }
    }

    @Test("A response whose result doesn't decode reports where")
    func resultErrorPath() throws {
        let path = try #require(
            failurePath(ListTools.self, #"{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":1}]}}"#))
        #expect(path.first == "result")
        #expect(path.contains("tools"))
    }

    @Test("A response whose error doesn't decode reports where")
    func errorErrorPath() throws {
        let path = try #require(
            failurePath(ListTools.self, #"{"jsonrpc":"2.0","id":1,"error":{"code":"bad","message":"m"}}"#))
        #expect(path.first == "error")
    }

    @Test("A response with neither result nor error throws dataCorrupted at the root path")
    func missingResultAndErrorThrowsDataCorrupted() throws {
        let data = #"{"jsonrpc":"2.0","id":1}"#.data(using: .utf8)!
        do {
            _ = try JSONDecoder().decode(Response<ListTools>.self, from: data)
            Issue.record("Expected DecodingError.dataCorrupted")
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.isEmpty)
            #expect(context.debugDescription == "Invalid response")
        }
    }

    @Test("A response with a null result reports result in its coding path")
    func nullResultErrorPath() throws {
        let path = try #require(
            failurePath(ListTools.self, #"{"jsonrpc":"2.0","id":1,"result":null}"#))
        #expect(path == ["result"])
    }

    @Test("Error response with null id round-trips and encodes id as JSON null")
    func nullIDErrorGoldenRoundTrip() throws {
        let error = MCPError.parseError("Unexpected token")
        let response = Response<EmptyMethod>(id: nil, error: error)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let encoded = try encoder.encode(response)
        let wire = try decoder.decode(Value.self, from: encoded)
        #expect(wire.objectValue?["jsonrpc"] == "2.0")
        #expect(wire.objectValue?["id"] == .null)
        #expect(wire.objectValue?["result"] == nil)
        #expect(wire.objectValue?["error"]?.objectValue?["code"] == -32700)

        let decoded = try decoder.decode(Response<EmptyMethod>.self, from: encoded)
        #expect(decoded.id == nil)
        if case .failure(let decodedError) = decoded.result {
            #expect(decodedError == error)
        } else {
            Issue.record("Expected failure result")
        }

        // Empty-string id remains distinct from null id.
        let emptyIDJSON = #"{"jsonrpc":"2.0","id":"","error":{"code":-32700,"message":"Parse error"}}"#
        let decodedEmpty = try decoder.decode(Response<EmptyMethod>.self, from: emptyIDJSON.data(using: .utf8)!)
        #expect(decodedEmpty.id == .string(""))
    }

    @Test("A success response with a null id throws DecodingError.dataCorrupted")
    func nullIDSuccessThrows() {
        let data = #"{"jsonrpc":"2.0","id":null,"result":{}}"#.data(using: .utf8)!
        do {
            _ = try JSONDecoder().decode(Response<EmptyMethod>.self, from: data)
            Issue.record("Expected DecodingError.dataCorrupted")
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.map(\.stringValue) == ["id"])
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }
    }

    @Test(
        "A null-id response with both result and error throws DecodingError.dataCorrupted",
        arguments: [
            #"{"jsonrpc":"2.0","id":null,"result":{},"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":null,"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"jsonrpc":"2.0","id":null,"result":1e400,"error":{"code":-32700,"message":"Parse error"}}"#,
        ])
    func nullIDResultAndErrorThrows(_ json: String) {
        let data = json.data(using: .utf8)!
        for decode in [
            { _ = try JSONDecoder().decode(Response<ListTools>.self, from: data) },
            { _ = try JSONDecoder().decode(AnyResponse.self, from: data) },
        ] {
            do {
                try decode()
                Issue.record("Expected DecodingError.dataCorrupted")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.map(\.stringValue) == ["id"])
            } catch {
                Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
            }
        }
    }

    @Test("Encoding a success response with a null id throws EncodingError.invalidValue")
    func encodingNullIDSuccessThrows() {
        let response = Response<EmptyMethod>(id: nil, result: .success(Empty()))
        do {
            _ = try JSONEncoder().encode(response)
            Issue.record("Expected EncodingError.invalidValue")
        } catch EncodingError.invalidValue(_, let context) {
            #expect(context.codingPath.map(\.stringValue) == ["id"])
        } catch {
            Issue.record("Expected EncodingError.invalidValue, got \(error)")
        }
    }

    @Test("A response missing the id key throws DecodingError.keyNotFound")
    func missingIDThrowsKeyNotFound() {
        let data = #"{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"}}"#.data(using: .utf8)!
        do {
            _ = try JSONDecoder().decode(Response<EmptyMethod>.self, from: data)
            Issue.record("Expected DecodingError.keyNotFound")
        } catch DecodingError.keyNotFound(let key, _) {
            #expect(key.stringValue == "id")
        } catch {
            Issue.record("Expected DecodingError.keyNotFound, got \(error)")
        }
    }
}
