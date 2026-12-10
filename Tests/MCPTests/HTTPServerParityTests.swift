import Foundation
import Synchronization
import Testing

@testable import MCP

@Suite("HTTP server API parity", .timeLimit(.minutes(1)))
struct HTTPServerParityTests {
    private func post(_ body: String, version: String? = nil) -> HTTPRequest {
        var headers = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"]
        headers[HTTPHeaderName.protocolVersion] = version
        return HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8))
    }

    @Test("Stateful prepare filters to served handshake revisions, including -32022")
    func prepareNarrowing() async throws {
        let transport = StatefulHTTPServerTransport(validators: [ProtocolVersionValidator()])
        await transport.prepare(servingProtocolVersions: [Version.v2026_07_28, Version.v2025_03_26])
        for version in [Version.v2025_11_25, Version.v2026_07_28] {
            let request = post(#"{"jsonrpc":"2.0","id":42,"method":"tools/list","params":{}}"#, version: version)
            let response = await transport.handleRequest(request)
            let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            #expect(response.statusCode == 400)
            #expect(body.objectValue?["id"] == .int(42))
            #expect(body.objectValue?["error"]?.objectValue?["code"] == .int(-32022))
            #expect(body.objectValue?["error"]?.objectValue?["data"]?.objectValue?["supported"] == .array([.string(Version.v2025_03_26)]))
        }
        await transport.disconnect()
    }

    private struct VersionObserver: HTTPRequestValidator {
        let expected: Set<String>
        func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
            #expect(context.supportedProtocolVersions == expected)
            return .ok()
        }
    }

    @Test("Every stateful validation context uses the prepared handshake set")
    func preparedContexts() async {
        let narrowed = StatefulHTTPServerTransport(validators: [
            VersionObserver(expected: [Version.v2025_03_26]),
        ])
        await narrowed.prepare(servingProtocolVersions: [Version.v2026_07_28, Version.v2025_03_26])
        let defaults = StatefulHTTPServerTransport(validators: [
            VersionObserver(expected: Set(Version.handshake)),
        ])
        for transport in [defaults, narrowed] {
            for method in ["POST", "GET", "DELETE", "OPTIONS"] {
                _ = await transport.handleRequest(HTTPRequest(method: method))
            }
            await transport.disconnect()
        }
    }

    private struct Reject: HTTPRequestValidator {
        func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
            .error(statusCode: 403, .invalidRequest("Denied"))
        }
    }

    @Test("POST validator errors echo numeric and string request IDs in both version paths")
    func validatorIDs() async throws {
        let transport = StatefulHTTPServerTransport(validators: [Reject()])
        for id in [Value.int(7), .string("request")] {
            for version in [Version.v2025_11_25, Version.v2026_07_28] {
                let data = try JSONEncoder().encode(Value.object([
                    "jsonrpc": "2.0", "id": id, "method": "tools/list", "params": [:],
                ]))
                let response = await transport.handleRequest(HTTPRequest(method: "POST",
                    headers: [HTTPHeaderName.protocolVersion: version], body: data))
                let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
                #expect(response.statusCode == 403)
                #expect(body.objectValue?["id"] == id)
            }
        }
        await transport.disconnect()
    }

    private final class CallCount: Sendable {
        let value = Mutex(0)
    }

    private struct CountingResponder: HTTPRequestValidator {
        let calls: CallCount
        func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
            calls.value.withLock { $0 += 1 }
            return .ok()
        }
    }

    @Test("Disconnected transports still run validators and responders first", arguments: [false, true])
    func disconnectOrder(stateful: Bool) async throws {
        // A responder still answers after disconnect(), without a session header.
        let calls = CallCount()
        let responder = CountingResponder(calls: calls)
        let answering: any HTTPServerTransport = stateful
            ? StatefulHTTPServerTransport(validators: [responder])
            : StatelessHTTPServerTransport(validators: [responder])
        await answering.disconnect()
        for method in ["GET", "HEAD", "OPTIONS"] {
            let response = await answering.handleRequest(HTTPRequest(method: method, path: "/mcp/server-card"))
            #expect(response.statusCode == 200)
            #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        }
        #expect(calls.value.withLock { $0 } == 3)

        // A validator's rejection wins, so a rejected caller can't tell a stopped
        // transport from a live one (Origin 403, Host 421, as before disconnect()).
        let guarded: any HTTPServerTransport = stateful
            ? StatefulHTTPServerTransport() : StatelessHTTPServerTransport()
        await guarded.disconnect()
        let body = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#
        var crossOrigin = post(body).headers
        crossOrigin[HTTPHeaderName.origin] = "https://other.example"
        let denied = await guarded.handleRequest(
            HTTPRequest(method: "POST", headers: crossOrigin, body: Data(body.utf8)))
        #expect(denied.statusCode == 403)
        var foreignHost = post(body).headers
        foreignHost[HTTPHeaderName.host] = "other.example"
        let misdirected = await guarded.handleRequest(
            HTTPRequest(method: "POST", headers: foreignHost, body: Data(body.utf8)))
        #expect(misdirected.statusCode == 421)

        // A request the validators accept gets the stopped transport's answer: 404 on the
        // stateless transport, 400 on a stateful one that never had a session.
        let accepted = await guarded.handleRequest(post(body))
        #expect(accepted.statusCode == (stateful ? 400 : 404))
        #expect(accepted.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("Stateful keep-alives reach open GET and POST streams repeatedly")
    func keepAliveCadence() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(20))
        let clock = ContinuousClock()
        let start = clock.now
        let initialized = await transport.handleRequest(post(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#))
        let session = try #require(initialized.headers[HTTPHeaderName.sessionID])
        let get = await transport.handleRequest(HTTPRequest(method: "GET",
            headers: [HTTPHeaderName.sessionID: session, "Accept": "text/event-stream"]))
        guard case .stream(let postStream) = initialized.body, case .stream(let getStream) = get.body else {
            Issue.record("Expected GET and POST SSE streams"); return
        }
        func twoComments(_ stream: AsyncThrowingStream<Data, any Error>) async throws -> ContinuousClock.Instant {
            var count = 0
            for try await data in stream {
                if data == Data(": keep-alive\n\n".utf8) { count += 1 }
                if count == 2 { return clock.now }
            }
            Issue.record("Stream ended before two comments"); return clock.now
        }
        async let postDone = twoComments(postStream)
        async let getDone = twoComments(getStream)
        let ends = try await [postDone, getDone]
        #expect(ends.allSatisfy { $0 - start >= .milliseconds(30) })
        #expect(ends.allSatisfy { $0 - start < .seconds(5) })
        await transport.disconnect()
    }

    @Test("Non-positive keep-alives disable comments; negative retry omits its field")
    func intervalNormalization() async throws {
        for interval in [nil, .zero, .seconds(-1)] as [Duration?] {
            let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: interval,
                retryInterval: .seconds(-1))
            #expect(await transport.keepAliveInterval == nil)
            let response = await transport.handleRequest(post(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#))
            guard case .stream(let stream) = response.body else { Issue.record("Expected SSE"); continue }
            var iterator = stream.makeAsyncIterator()
            let first = try #require(try await iterator.next())
            #expect(!String(decoding: first, as: UTF8.self).contains("retry:"))
            await transport.disconnect()
            #expect(try await iterator.next() == nil)
        }
        #expect(StatelessHTTPServerTransport.maximumBufferedMessages == 1024)
        #expect(StatefulHTTPServerTransport.maximumBufferedSSEEvents == 1024)
    }

    @Test("Protected metadata has sorted, unescaped JSON and supports HTTP methods")
    func metadataMethods() throws {
        let metadata = OAuthProtectedResourceMetadata(resource: "https://example.com/mcp",
            authorizationServers: ["https://auth.example.com"], scopesSupported: ["read"])
        let responder = ProtectedResourceMetadataResponder(metadata: metadata)
        let path = "/.well-known/oauth-protected-resource/mcp"
        let get = try #require(responder.response(to: HTTPRequest(method: "GET", path: path)))
        let expected = Data(#"{"authorization_servers":["https://auth.example.com"],"resource":"https://example.com/mcp","scopes_supported":["read"]}"#.utf8)
        #expect(get.bodyData == expected)
        #expect(String(decoding: try #require(get.bodyData), as: UTF8.self).contains("https://example.com"))
        let head = try #require(responder.response(to: HTTPRequest(method: "HEAD", path: path)))
        #expect(head.headers == get.headers)
        #expect(head.headers["Content-Length"] == get.bodyData.map { String($0.count) })
        if case .empty = head.body {} else { Issue.record("HEAD must use .empty") }
        let options = try #require(responder.response(to: HTTPRequest(method: "OPTIONS", path: path)))
        #expect(options.statusCode == 204)
        if case .empty = options.body {} else { Issue.record("OPTIONS must use .empty") }
        for method in ["OPTIONS", "POST", "PUT", "DELETE"] {
            let response = try #require(responder.response(to: HTTPRequest(method: method, path: path)))
            #expect(response.headers[HTTPHeaderName.allow] == "GET, HEAD, OPTIONS")
            #expect(response.statusCode == (method == "OPTIONS" ? 204 : 405))
        }
        #expect(responder.response(to: HTTPRequest(method: "GET", path: "/other")) == nil)
        #expect(responder.response(to: HTTPRequest(method: "GET", path: "/.well-known/oauth-protected-resourceX")) == nil)
    }

    private struct Unencodable: Encodable {
        func encode(to encoder: any Encoder) throws { throw Failure.invalid }
        enum Failure: Error { case invalid }
    }

    @Test("Metadata encoding failure never returns an empty 200")
    func metadataEncodingFailure() {
        let responder = ProtectedResourceMetadataResponder(encoding: Unencodable())
        for method in ["GET", "HEAD"] {
            let response = responder.response(to: HTTPRequest(method: method,
                path: "/.well-known/oauth-protected-resource"))
            #expect(response?.statusCode == 500)
            if method == "HEAD" {
                if case .empty? = response?.body {} else { Issue.record("Failed HEAD must use .empty") }
            }
        }
    }

    @Test("Metadata encoding failures survive HTTP transport routing", arguments: [false, true])
    func routedMetadataFailure(stateful: Bool) async throws {
        let responder = ProtectedResourceMetadataResponder(encoding: Unencodable())
        let transport: any HTTPServerTransport = stateful
            ? StatefulHTTPServerTransport(validators: [responder])
            : StatelessHTTPServerTransport(validators: [responder])
        for method in ["GET", "HEAD"] {
            let response = await transport.handleRequest(HTTPRequest(method: method,
                path: "/.well-known/oauth-protected-resource"))
            #expect(response.statusCode == 500)
            if method == "HEAD" {
                if case .empty = response.body {} else { Issue.record("Failed HEAD must use .empty") }
            }
        }
        await transport.disconnect()
    }

    @Test("HTTP error headers merge and error IDs remain attachable")
    func errorHeaders() throws {
        let response = HTTPResponse.error(statusCode: 401, .invalidRequest("Denied"),
            sessionID: "session", headers: ["X-Trace": "trace"]).withRequestID(.number(7))
        #expect(response.headers["X-Trace"] == "trace")
        #expect(response.headers[HTTPHeaderName.sessionID] == "session")
        #expect(response.headers[HTTPHeaderName.contentType] == "application/json")
        let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        #expect(body.objectValue?["id"] == .int(7))
    }
}
