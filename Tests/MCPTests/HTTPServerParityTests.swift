import Foundation
import Synchronization
import Testing

@testable import MCP

@Suite("HTTP server API parity", .timeLimit(.minutes(2)))
struct HTTPServerParityTests {
    private func post(_ body: String, version: String? = nil) -> HTTPRequest {
        var headers = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"]
        headers[HTTPHeaderName.protocolVersion] = version
        return HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8))
    }

    private static let pingBody = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#
    private static let initializeBody =
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#

    private func jsonID(_ response: HTTPResponse) throws -> Value? {
        try json(response).objectValue?["id"]
    }

    /// The decoded body. Error bodies are encoded without sorted keys, so compare
    /// them decoded, never byte for byte.
    private func json(_ response: HTTPResponse) throws -> Value {
        try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
    }

    /// Runs `body`, then `cleanup`, awaited on both the success and the error path.
    private func withCleanup(_ body: () async throws -> Void, cleanup: () async -> Void) async throws {
        do {
            try await body()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    private static func isKeepAlive(_ data: Data) -> Bool { data == Data(": keep-alive\n\n".utf8) }

    @Test("Stateful prepare filters to served handshake revisions, including -32022")
    func prepareNarrowing() async throws {
        let transport = StatefulHTTPServerTransport(validators: [ProtocolVersionValidator()])
        await transport.prepare(servingProtocolVersions: [Version.v2026_07_28, Version.v2025_03_26])
        try await transport.connect()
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
        let body = Self.pingBody
        var crossOrigin = post(body).headers
        crossOrigin[HTTPHeaderName.origin] = "https://other.example"
        let denied = await guarded.handleRequest(
            HTTPRequest(method: "POST", headers: crossOrigin, body: Data(body.utf8)))
        #expect(denied.statusCode == 403)
        #expect(try jsonID(denied) == .int(7))
        var foreignHost = post(body).headers
        foreignHost[HTTPHeaderName.host] = "other.example"
        let misdirected = await guarded.handleRequest(
            HTTPRequest(method: "POST", headers: foreignHost, body: Data(body.utf8)))
        #expect(misdirected.statusCode == 421)
        #expect(try jsonID(misdirected) == .int(7))

        // A same-origin POST without a session: the stateless transport answers 404; a
        // stateful one answers 400, as it would before disconnect(). Accepted requests on
        // an initialized stateful session are covered by terminatedMatchesLive.
        let plain = await guarded.handleRequest(post(body))
        #expect(plain.statusCode == (stateful ? 400 : 404))
        #expect(try jsonID(plain) == .int(7))
        #expect(plain.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("A terminated stateful session answers POSTs as a live one, JSON-RPC id included",
        arguments: [false, true])
    func terminatedMatchesLive(bound: Bool) async throws {
        let principalHeader = "X-Test-Principal"
        var principal: StatefulHTTPServerTransport.SessionPrincipal?
        if bound {
            principal = { $0.value(forHeader: principalHeader) }
        }
        let transport = StatefulHTTPServerTransport(
            validators: [SessionValidator()], keepAliveInterval: nil, sessionPrincipal: principal)
        try await transport.connect()
        func request(session: String?, principal: String? = "alice", body: String = Self.pingBody) -> HTTPRequest {
            var headers = post(body).headers
            headers[HTTPHeaderName.sessionID] = session
            headers[principalHeader] = principal
            return HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8))
        }
        let initialized = await transport.handleRequest(request(session: nil, body: Self.initializeBody))
        let session = try #require(initialized.headers[HTTPHeaderName.sessionID])

        // Requests that get an error both before and after the session ends.
        var probes = [request(session: "not-the-session")]
        if bound { probes.append(request(session: session, principal: "mallory")) }
        var live: [HTTPResponse] = []
        for probe in probes { live.append(await transport.handleRequest(probe)) }
        await transport.disconnect()
        for (probe, before) in zip(probes, live) {
            let after = await transport.handleRequest(probe)
            #expect(after.statusCode == before.statusCode)
            #expect(try json(after) == json(before), "a terminated session must answer as a live one")
            #expect(try jsonID(after) == .int(7))
        }

        // The rightful client's next request: an unbound session says it ended; a bound
        // one answers as an unknown session. Both echo the id.
        let next = await transport.handleRequest(request(session: session))
        #expect(next.statusCode == 404)
        #expect(try jsonID(next) == .int(7))
        if bound {
            #expect(try json(next) == json(live[0]))
        }
    }

    private actor Gate {
        private var entered = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var open = false
        func enter() async {
            entered = true
            guard !open else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        var hasEntered: Bool { entered }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    private struct GatedReject: HTTPRequestValidator {
        let gate: Gate
        func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
            await gate.enter()
            return .error(statusCode: 403, .invalidRequest("Denied"))
        }
    }

    @Test("A stateless rejection wins when disconnect() lands while its validator runs",
        arguments: ["POST", "PUT"])
    func statelessDisconnectDuringRejection(method: String) async throws {
        let gate = Gate()
        let transport = StatelessHTTPServerTransport(validators: [GatedReject(gate: gate)], keepAliveInterval: nil)
        let request = HTTPRequest(method: method, headers: post(Self.pingBody).headers, body: Data(Self.pingBody.utf8))
        let pending = Task { await transport.handleRequest(request) }
        try await withCleanup {
            #expect(await eventually { await gate.hasEntered })
            await transport.disconnect()
            await gate.release()
            let response = await pending.value
            #expect(response.statusCode == 403)
            if method == "POST" {
                let id = try jsonID(response)
                #expect(id == .int(7))
            }
        } cleanup: {
            await gate.release()
            _ = await pending.value
        }
    }

    @Test("Stateful keep-alives reach open, resumed GET and POST streams and are never stored")
    func keepAliveCadence() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .milliseconds(20))
        try await transport.connect()
        try await withCleanup {
            let initialized = await transport.handleRequest(post(Self.initializeBody))
            let session = try #require(initialized.headers[HTTPHeaderName.sessionID])
            let get = await transport.handleRequest(HTTPRequest(method: "GET",
                headers: [HTTPHeaderName.sessionID: session, "Accept": "text/event-stream"]))
            guard case .stream(let postStream) = initialized.body, case .stream(let getStream) = get.body else {
                Issue.record("Expected GET and POST SSE streams"); return
            }
            /// Reads until two keep-alive comments; returns the stream's priming event ID.
            func twoComments(_ stream: AsyncThrowingStream<Data, any Error>) async throws -> String? {
                var count = 0
                var primingID: String?
                for try await data in stream {
                    let text = String(decoding: data, as: UTF8.self)
                    if primingID == nil, text.hasPrefix("id: ") {
                        primingID = text.dropFirst(4).prefix { $0 != "\n" }.description
                    }
                    if Self.isKeepAlive(data) { count += 1 }
                    if count == 2 { return primingID }
                }
                Issue.record("Stream ended before two comments")
                return primingID
            }
            async let postDone = twoComments(postStream)
            async let getDone = twoComments(getStream)
            let (_, getPriming) = try await (postDone, getDone)
            // Comments are never stored for replay.
            #expect(await transport.storedEventIDs.isEmpty)

            // A GET resumed from the priming event gets keep-alives too.
            let lastEventID = try #require(getPriming)
            let resumed = await transport.handleRequest(HTTPRequest(method: "GET", headers: [
                HTTPHeaderName.sessionID: session, "Accept": "text/event-stream", "Last-Event-ID": lastEventID,
            ]))
            #expect(resumed.statusCode == 200)
            guard case .stream(let resumedStream) = resumed.body else {
                Issue.record("Expected a resumed SSE stream"); return
            }
            _ = try await twoComments(resumedStream)
            #expect(await transport.storedEventIDs.isEmpty)
        } cleanup: {
            await transport.disconnect()
        }
    }

    @Test("A huge keep-alive interval does not overflow the clock")
    func hugeKeepAlive() async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: .seconds(Int64.max))
        #expect(await transport.keepAliveInterval == .seconds(Int64.max))
        try await transport.connect()
        try await withCleanup {
            let initialized = await transport.handleRequest(post(Self.initializeBody))
            #expect(initialized.statusCode == 200)
            // Reading past the priming event starts the keep-alive timer with this interval.
            guard case .stream(let stream) = initialized.body else {
                Issue.record("Expected SSE stream")
                return
            }
            let received = Mutex(0)
            let reader = Task {
                for try await _ in stream {
                    received.withLock { $0 += 1 }
                }
            }
            #expect(await eventually { received.withLock { $0 } >= 1 })
            reader.cancel()
            _ = try? await reader.value
            #expect(received.withLock { $0 } == 1)
        } cleanup: {
            await transport.disconnect()
        }
    }

    @Test("SSE priming follows the prepared revisions", arguments: [true, false])
    func primingFollowsPreparedVersions(narrowed: Bool) async throws {
        let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: nil)
        if narrowed {
            // 2024-11-05 has no priming events; the client asks for a newer revision.
            await transport.prepare(servingProtocolVersions: [Version.v2026_07_28, Version.v2024_11_05])
        }
        try await transport.connect()
        let initialized = await transport.handleRequest(post(Self.initializeBody))
        let session = try #require(initialized.headers[HTTPHeaderName.sessionID])
        // No MCP-Protocol-Version header: the newest served revision applies.
        let get = await transport.handleRequest(HTTPRequest(method: "GET",
            headers: [HTTPHeaderName.sessionID: session, "Accept": "text/event-stream"]))
        guard case .stream(let postStream) = initialized.body, case .stream(let getStream) = get.body else {
            Issue.record("Expected GET and POST SSE streams"); return
        }
        await transport.disconnect()
        for stream in [postStream, getStream] {
            var chunks: [Data] = []
            for try await chunk in stream { chunks.append(chunk) }
            let primed = chunks.contains { String(decoding: $0, as: UTF8.self).hasPrefix("id: ") }
            #expect(primed == !narrowed)
        }
    }

    @Test("Non-positive keep-alives disable comments; negative retry omits its field")
    func intervalNormalization() async throws {
        for interval in [nil, .zero, .seconds(-1)] as [Duration?] {
            let transport = StatefulHTTPServerTransport(validators: [], keepAliveInterval: interval,
                retryInterval: .seconds(-1))
            #expect(await transport.keepAliveInterval == nil)
            try await transport.connect()
            let response = await transport.handleRequest(post(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#))
            guard case .stream(let stream) = response.body else { Issue.record("Expected SSE"); continue }
            var iterator = stream.makeAsyncIterator()
            let first = try #require(try await iterator.next())
            #expect(!String(decoding: first, as: UTF8.self).contains("retry:"))
            await transport.disconnect()
            #expect(try await iterator.next() == nil)
        }
        #expect(await StatefulHTTPServerTransport().keepAliveInterval == .seconds(15))

        // A zero retry interval is kept: it asks for immediate reconnection.
        let immediate = StatefulHTTPServerTransport(validators: [], keepAliveInterval: nil, retryInterval: .zero)
        try await immediate.connect()
        let response = await immediate.handleRequest(post(Self.initializeBody))
        guard case .stream(let stream) = response.body else { Issue.record("Expected SSE"); return }
        var iterator = stream.makeAsyncIterator()
        let first = try #require(try await iterator.next())
        #expect(String(decoding: first, as: UTF8.self).contains("retry: 0\n"))
        await immediate.disconnect()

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
        // GET leaves Content-Length to the adapter, as ServerCardResponder does; HEAD states it.
        #expect(get.headers["Content-Length"] == nil)
        #expect(head.headers[HTTPHeaderName.contentType] == get.headers[HTTPHeaderName.contentType])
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
                let getFailure = responder.response(to: HTTPRequest(method: "GET",
                    path: "/.well-known/oauth-protected-resource"))
                #expect(response?.headers["Content-Length"] == getFailure?.bodyData.map { String($0.count) })
                #expect(response?.headers[HTTPHeaderName.contentType]
                    == getFailure?.headers[HTTPHeaderName.contentType])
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
