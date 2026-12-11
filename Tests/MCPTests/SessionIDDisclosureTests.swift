import Foundation
import Logging
import Testing

@testable import MCP

private struct DisclosureSessionIDGenerator: SessionIDGenerator {
    func makeSessionID() -> String { "test-session-secret" }
}

private struct UnicodeDisclosureSessionIDGenerator: SessionIDGenerator {
    func makeSessionID() -> String { "test-session-secreK" }
}

private struct ServiceUnavailableValidator: HTTPRequestValidator {
    func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        .error(statusCode: 503, .internalError("Service Unavailable"))
    }
}

private struct LegacySessionHeaderValidator: HTTPRequestValidator {
    func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        guard request.method == "GET" else { return nil }
        return .error(statusCode: 401, .invalidRequest("Unauthorized"), sessionID: context.sessionID)
    }
}

@Suite("HTTP session response headers")
struct SessionIDDisclosureTests {
    private let sessionID = "test-session-secret"

    private func makeBearerValidator() -> BearerTokenValidator {
        BearerTokenValidator(
            resourceMetadataURL: URL(string: "https://example.com/.well-known/oauth-protected-resource/mcp")!,
            resourceIdentifier: URL(string: "https://example.com/mcp")!,
            tokenVerifier: { _, _, _ in .valid(BearerTokenInfo()) })
    }

    @Test("SessionValidator does not disclose the expected ID")
    func sessionValidator() throws {
        let validator = SessionValidator()
        let context = HTTPValidationContext(method: "POST", sessionID: sessionID)
        let missing = try #require(validator.validate(HTTPRequest(method: "POST"), context: context))
        #expect(missing.statusCode == 400)
        #expect(missing.headers[HTTPHeaderName.sessionID] == nil)

        let wrong = try #require(validator.validate(HTTPRequest(
            method: "POST", headers: [HTTPHeaderName.sessionID: "wrong"]), context: context))
        #expect(wrong.statusCode == 404)
        #expect(wrong.headers[HTTPHeaderName.sessionID] == nil)

        let byteDifferent = try #require(SessionValidator().validate(HTTPRequest(
            method: "POST", headers: [HTTPHeaderName.sessionID: "test-session-secre\u{212A}"]),
            context: HTTPValidationContext(method: "POST", sessionID: "test-session-secreK")))
        #expect(byteDifferent.statusCode == 404)
        #expect(byteDifferent.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("Built-in validator rejections do not disclose the context session ID")
    func builtInValidators() async throws {
        let context = HTTPValidationContext(
            method: "POST", sessionID: sessionID,
            supportedProtocolVersions: Set(Version.handshake))
        let origin = try #require(OriginValidator.localhost().validate(
            HTTPRequest(method: "POST", headers: [HTTPHeaderName.origin: "https://other.example"]),
            context: context))
        let accept = try #require(AcceptHeaderValidator(mode: .requiresEventStream).validate(
            HTTPRequest(method: "POST", headers: [HTTPHeaderName.accept: "application/json"]),
            context: context))
        let contentType = try #require(ContentTypeValidator().validate(
            HTTPRequest(method: "POST", headers: [HTTPHeaderName.contentType: "text/plain"]),
            context: context))
        let version = try #require(ProtocolVersionValidator().validate(
            HTTPRequest(method: "POST", headers: [HTTPHeaderName.protocolVersion: "unsupported"]),
            context: context))
        let bearer = try #require(await makeBearerValidator().validate(HTTPRequest(method: "POST"), context: context))
        for response in [origin, accept, contentType, version, bearer] {
            #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        }
    }

    private var headers: [String: String] {
        [
            HTTPHeaderName.host: "localhost:3001",
            HTTPHeaderName.accept: "application/json, text/event-stream",
            HTTPHeaderName.contentType: "application/json",
        ]
    }

    private func startSession(
        validators: [any HTTPRequestValidator] = StatefulHTTPServerTransport.defaultValidators,
        authorization: String? = nil
    ) async throws -> StatefulHTTPServerTransport {
        let transport = StatefulHTTPServerTransport(
            sessionIDGenerator: DisclosureSessionIDGenerator(), validators: validators)
        try await transport.connect()
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#.utf8)
        var initializationHeaders = headers
        initializationHeaders[HTTPHeaderName.authorization] = authorization
        let response = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: initializationHeaders, body: body))
        #expect(response.statusCode == 200)
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)
        return transport
    }

    @Test("Unknown callers never receive the live session ID")
    func unknownCaller() async throws {
        let transport = try await startSession()
        let ping = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
        let initialize = Data(#"{"jsonrpc":"2.0","id":3,"method":"initialize"}"#.utf8)
        var wrong = headers
        wrong[HTTPHeaderName.sessionID] = "wrong"
        var badOrigin = headers
        badOrigin[HTTPHeaderName.origin] = "https://other.example"
        var badHost = headers
        badHost[HTTPHeaderName.host] = "other.example"
        var badAccept = headers
        badAccept[HTTPHeaderName.accept] = "application/json"
        var badType = headers
        badType[HTTPHeaderName.contentType] = "text/plain"
        var badVersion = headers
        badVersion[HTTPHeaderName.protocolVersion] = "unsupported"
        let requests: [(HTTPRequest, Int)] = [
            (.init(method: "POST", headers: headers, body: ping), 400),
            (.init(method: "POST", headers: wrong, body: ping), 404),
            (.init(method: "POST", headers: headers, body: nil), 400),
            (.init(method: "POST", headers: headers, body: Data("{not json".utf8)), 400),
            (.init(method: "POST", headers: badOrigin, body: ping), 403),
            (.init(method: "POST", headers: badHost, body: ping), 421),
            (.init(method: "POST", headers: badAccept, body: ping), 406),
            (.init(method: "POST", headers: badType, body: ping), 415),
            (.init(method: "POST", headers: badVersion, body: ping), 400),
            (.init(method: "POST", headers: headers, body: initialize), 400),
            (.init(method: "PUT", headers: headers), 405),
            (.init(method: "OPTIONS", headers: headers), 405),
        ]
        for (request, status) in requests {
            let response = await transport.handleRequest(request)
            #expect(response.statusCode == status)
            #expect(response.headers[HTTPHeaderName.sessionID] == nil, "\(request.method) \(response.statusCode)")
        }
        for body in [Data(), Data("{not json".utf8)] {
            let response = await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: body))
            let json = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            #expect(json.objectValue?["error"]?.objectValue?["code"] == .int(-32600))
        }
        await transport.disconnect()
    }

    @Test("A matching session ID is still echoed on accepted requests")
    func knownCaller() async throws {
        let transport = try await startSession()
        var known = headers
        known[HTTPHeaderName.sessionID] = sessionID
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        let response = await transport.handleRequest(HTTPRequest(method: "POST", headers: known, body: notification))
        #expect(response.statusCode == 202)
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)
        let stream = await transport.handleRequest(HTTPRequest(method: "GET", headers: known))
        #expect(stream.statusCode == 200)
        #expect(stream.headers[HTTPHeaderName.sessionID] == sessionID)
        let malformed = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: known, body: Data("{not json".utf8)))
        #expect(malformed.statusCode == 400)
        #expect(malformed.headers[HTTPHeaderName.sessionID] == sessionID)
        let method = await transport.handleRequest(HTTPRequest(method: "PUT", headers: known))
        #expect(method.statusCode == 405)
        #expect(method.headers[HTTPHeaderName.sessionID] == sessionID)
        await transport.disconnect()
    }

    @Test("A known caller keeps its session ID on transport errors")
    func knownCallerErrors() async throws {
        let transport = try await startSession()
        var known = headers
        known[HTTPHeaderName.sessionID] = sessionID

        let stream = await transport.handleRequest(HTTPRequest(method: "GET", headers: known))
        #expect(stream.statusCode == 200)
        let secondStream = await transport.handleRequest(HTTPRequest(method: "GET", headers: known))
        #expect(secondStream.statusCode == 409)
        #expect(secondStream.headers[HTTPHeaderName.sessionID] == sessionID)

        var badEventID = known
        badEventID[HTTPHeaderName.lastEventID] = "bogus"
        let invalidResume = await transport.handleRequest(HTTPRequest(method: "GET", headers: badEventID))
        #expect(invalidResume.statusCode == 400)
        #expect(invalidResume.headers[HTTPHeaderName.sessionID] == sessionID)

        let invalidMessage = Data(#"{"jsonrpc":"2.0","id":5}"#.utf8)
        let invalidPost = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: known, body: invalidMessage))
        #expect(invalidPost.statusCode == 400)
        #expect(invalidPost.headers[HTTPHeaderName.sessionID] == sessionID)
        await transport.disconnect()
    }

    @Test("An unauthenticated request cannot learn the session ID")
    func bearerRejection() async throws {
        let bearer = makeBearerValidator()
        let transport = try await startSession(validators: [
            OriginValidator.localhost(),
            bearer,
            SessionValidator(),
        ], authorization: "Bearer valid")
        let ping = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
        for method in ["POST", "PUT"] {
            let response = await transport.handleRequest(
                HTTPRequest(method: method, headers: headers, body: ping))
            #expect(response.statusCode == 401)
            #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        }
        await transport.disconnect()
    }

    @Test("Custom validator responses cannot disclose a session ID")
    func customValidator() async throws {
        let transport = try await startSession(validators: [LegacySessionHeaderValidator()])
        let unknown = await transport.handleRequest(HTTPRequest(method: "GET"))
        #expect(unknown.statusCode == 401)
        #expect(unknown.headers[HTTPHeaderName.sessionID] == nil)
        var known = headers
        known[HTTPHeaderName.sessionID] = sessionID
        let matching = await transport.handleRequest(HTTPRequest(method: "GET", headers: known))
        #expect(matching.statusCode == 401)
        #expect(matching.headers[HTTPHeaderName.sessionID] == nil)
        await transport.disconnect()
    }

    @Test("A public card response never carries the active session ID")
    func publicCardDoesNotEchoSession() async throws {
        let card = ServerCard(
            name: "com.example/test", version: "1.0.0", description: "Test server.",
            remotes: [.init(type: .streamableHTTP, url: "https://example.com/mcp")])
        let responder = try ServerCardResponder(card: card)
        let metadata = ProtectedResourceMetadataResponder(metadata: OAuthProtectedResourceMetadata(
            resource: "https://example.com/mcp", authorizationServers: ["https://example.com/auth"]))
        let transport = try await startSession(validators: [responder, metadata, SessionValidator()])
        var known = headers
        known[HTTPHeaderName.sessionID] = sessionID
        let response = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: known, path: "/mcp/server-card"))
        #expect(response.statusCode == 200)
        #expect(response.headers[HTTPHeaderName.cacheControl] == "public, max-age=3600")
        #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        let preflight = await transport.handleRequest(
            HTTPRequest(method: "OPTIONS", headers: known, path: "/mcp/server-card"))
        #expect(preflight.statusCode == 204)
        #expect(preflight.headers[HTTPHeaderName.sessionID] == nil)
        var revalidation = known
        revalidation[HTTPHeaderName.ifNoneMatch] = response.headers[HTTPHeaderName.etag]
        let cached = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: revalidation, path: "/mcp/server-card"))
        #expect(cached.statusCode == 304)
        #expect(cached.headers[HTTPHeaderName.sessionID] == nil)
        let discovery = await transport.handleRequest(HTTPRequest(
            method: "GET", headers: known, path: "/.well-known/oauth-protected-resource/mcp"))
        #expect(discovery.statusCode == 200)
        #expect(discovery.headers[HTTPHeaderName.sessionID] == nil)
        await transport.disconnect()
    }

    @Test("Authentication rejection does not echo a supplied session ID")
    func rejectedBearerDoesNotEchoSession() async throws {
        let transport = try await startSession(
            validators: [OriginValidator.localhost(), makeBearerValidator(), SessionValidator()],
            authorization: "Bearer valid")
        var known = headers
        known[HTTPHeaderName.sessionID] = sessionID
        let response = await transport.handleRequest(HTTPRequest(method: "GET", headers: known))
        #expect(response.statusCode == 401)
        #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        var badOrigin = known
        badOrigin[HTTPHeaderName.origin] = "https://other.example"
        let origin = await transport.handleRequest(HTTPRequest(method: "GET", headers: badOrigin))
        #expect(origin.statusCode == 403)
        #expect(origin.headers[HTTPHeaderName.sessionID] == nil)
        var badHost = known
        badHost[HTTPHeaderName.host] = "other.example"
        let host = await transport.handleRequest(HTTPRequest(method: "GET", headers: badHost))
        #expect(host.statusCode == 421)
        #expect(host.headers[HTTPHeaderName.sessionID] == nil)
        await transport.disconnect()
    }

    @Test("A terminated session compares IDs byte for byte without validators")
    func terminatedSessionIDIsByteExact() async throws {
        let transport = StatefulHTTPServerTransport(
            sessionIDGenerator: UnicodeDisclosureSessionIDGenerator(), validators: [])
        try await transport.connect()
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#.utf8)
        let initialized = await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: body))
        #expect(initialized.statusCode == 200)
        await transport.disconnect()
        let different = await transport.handleRequest(HTTPRequest(
            method: "GET", headers: [HTTPHeaderName.sessionID: "test-session-secre\u{212A}"]))
        #expect(different.statusCode == 404)
        #expect(different.headers[HTTPHeaderName.sessionID] == nil)
        let exact = await transport.handleRequest(HTTPRequest(
            method: "GET", headers: [HTTPHeaderName.sessionID: "test-session-secreK"]))
        #expect(exact.statusCode == 404)
        #expect(exact.headers[HTTPHeaderName.sessionID] == "test-session-secreK")
    }

    @Test("Session lifecycle logs omit the raw ID")
    func sessionLogs() async throws {
        let captured = CapturingLogHandler(minimumLevel: .info)
        let logger = Logger(label: "mcp.test.session-disclosure") { _ in captured }
        let transport = StatefulHTTPServerTransport(
            sessionIDGenerator: DisclosureSessionIDGenerator(), validators: [], logger: logger)
        try await transport.connect()
        let firstInitialize = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#.utf8)
        _ = await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: firstInitialize))
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"Refused"}}"#.utf8))
        let secondInitialize = Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#.utf8)
        _ = await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: secondInitialize))
        await transport.disconnect()
        #expect(captured.messages.contains { $0.contains("Session initialized") })
        #expect(captured.messages.contains { $0.contains("Initialization failed; session dropped") })
        #expect(captured.messages.contains { $0.contains("Terminating session") })
        for entry in captured.entries {
            #expect(!entry.message.contains(sessionID), "\(entry.message)")
            #expect(
                !entry.metadata.values.contains { $0.description.contains(sessionID) },
                "\(entry.message): \(entry.metadata)")
        }
    }

    @Test("Unsupported methods keep Bearer challenges and responder status")
    func unsupportedMethodResponses() async throws {
        let bearer = makeBearerValidator()
        let stateful = StatefulHTTPServerTransport(validators: [bearer])
        let stateless = StatelessHTTPServerTransport(validators: [bearer])
        let malformedHeaders = [HTTPHeaderName.authorization: "Bearer"]
        for response in [
            await stateful.handleRequest(HTTPRequest(method: "PUT", headers: malformedHeaders)),
            await stateful.handleRequest(HTTPRequest(method: "OPTIONS", headers: malformedHeaders)),
            await stateless.handleRequest(HTTPRequest(method: "PUT", headers: malformedHeaders)),
            await stateless.handleRequest(HTTPRequest(method: "GET", headers: malformedHeaders)),
        ] {
            #expect(response.statusCode == 400)
            #expect(response.headers[HTTPHeaderName.wwwAuthenticate]?.contains("invalid_request") == true)
        }

        let card = ServerCard(
            name: "com.example/test", version: "1.0.0", description: "Test server.",
            remotes: [.init(type: .streamableHTTP, url: "https://example.com/mcp")])
        let responder = try ServerCardResponder(card: card)
        let withCard = StatefulHTTPServerTransport(validators: [responder])
        let statelessWithCard = StatelessHTTPServerTransport(validators: [responder])
        let cardRequest = HTTPRequest(method: "PUT", path: "/mcp/server-card")
        for response in [await withCard.handleRequest(cardRequest), await statelessWithCard.handleRequest(cardRequest)] {
            #expect(response.statusCode == 405)
            #expect(response.headers[HTTPHeaderName.allow] == "GET, HEAD, OPTIONS")
        }

        let unavailable = StatefulHTTPServerTransport(validators: [ServiceUnavailableValidator()])
        #expect(await unavailable.handleRequest(HTTPRequest(method: "PUT")).statusCode == 503)
    }

    @Test("Rejected Origin wins over a malformed body in both transports")
    func originBeforeParsing() async throws {
        var rejected = headers
        rejected[HTTPHeaderName.origin] = "https://other.example"
        let stateful = StatefulHTTPServerTransport()
        let stateless = StatelessHTTPServerTransport()
        try await stateful.connect()
        try await stateless.connect()
        for body in [Data(), Data("{not json".utf8)] {
            let request = HTTPRequest(method: "POST", headers: rejected, body: body)
            #expect(await stateful.handleRequest(request).statusCode == 403)
            #expect(await stateless.handleRequest(request).statusCode == 403)
        }
        await stateful.disconnect()
        await stateless.disconnect()
    }

    @Test("Authentication wins over malformed JSON in both transports")
    func bearerBeforeParsing() async throws {
        let bearer = makeBearerValidator()
        let stateful = StatefulHTTPServerTransport(validators: [bearer])
        let stateless = StatelessHTTPServerTransport(validators: [bearer])
        try await stateful.connect()
        try await stateless.connect()
        let request = HTTPRequest(method: "POST", headers: headers, body: Data("{not json".utf8))
        #expect(await stateful.handleRequest(request).statusCode == 401)
        #expect(await stateless.handleRequest(request).statusCode == 401)
        await stateful.disconnect()
        await stateless.disconnect()
    }

    @Test("Validator rejection wins over 405")
    func validatorBeforeMethod() async throws {
        let transport = try await startSession()
        var rejected = headers
        rejected[HTTPHeaderName.origin] = "https://other.example"
        let response = await transport.handleRequest(HTTPRequest(method: "PUT", headers: rejected))
        #expect(response.statusCode == 403)
        #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        await transport.disconnect()
    }

    @Test("Stateless unsupported methods keep security rejections and otherwise return 405")
    func statelessMethodPrecedence() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        var badOrigin = headers
        badOrigin[HTTPHeaderName.origin] = "https://other.example"
        var badHost = headers
        badHost[HTTPHeaderName.host] = "other.example"
        #expect(await transport.handleRequest(HTTPRequest(method: "PUT", headers: badOrigin)).statusCode == 403)
        #expect(await transport.handleRequest(HTTPRequest(method: "PUT", headers: badHost)).statusCode == 421)
        #expect(await transport.handleRequest(HTTPRequest(method: "GET")).statusCode == 405)
        await transport.disconnect()

        let bearer = makeBearerValidator()
        let authenticated = StatelessHTTPServerTransport(validators: [bearer])
        try await authenticated.connect()
        #expect(await authenticated.handleRequest(HTTPRequest(method: "PUT")).statusCode == 401)
        await authenticated.disconnect()
    }

    @Test("Responder answers never carry the session ID")
    func responderAnswers() async throws {
        let card = ServerCard(
            name: "com.example/weather", version: "1.2.0", description: "Current weather for a city.",
            title: "Weather",
            remotes: [.init(type: .streamableHTTP, url: "https://example.com/mcp", supportedProtocolVersions: ["2025-11-25"])])
        let responder = try ServerCardResponder(card: card, endpointPath: "/mcp/")
        let transport = try await startSession(validators: [responder, SessionValidator()])
        var known = headers
        known[HTTPHeaderName.sessionID] = sessionID
        for method in ["GET", "HEAD", "OPTIONS"] {
            let response = await transport.handleRequest(
                HTTPRequest(method: method, headers: known, body: nil, path: "/mcp/server-card"))
            #expect(response.statusCode < 300, "\(method)")
            #expect(response.headers[HTTPHeaderName.sessionID] == nil, "\(method)")
        }
        await transport.disconnect()
    }

    @Test("A malformed Bearer header gets its 400 challenge, not 405, in both transports")
    func malformedBearerOnUnsupportedMethod() async throws {
        let stateful = StatefulHTTPServerTransport(validators: [makeBearerValidator()])
        let stateless = StatelessHTTPServerTransport(validators: [makeBearerValidator()])
        try await stateful.connect()
        try await stateless.connect()
        let request = HTTPRequest(method: "PUT", headers: [HTTPHeaderName.authorization: "Bearer a b"])
        for response in [await stateful.handleRequest(request), await stateless.handleRequest(request)] {
            #expect(response.statusCode == 400)
            #expect(response.headers[HTTPHeaderName.wwwAuthenticate] != nil)
        }
        await stateful.disconnect()
        await stateless.disconnect()
    }

    @Test("ProtocolVersionValidator rejections do not carry the session ID")
    func protocolVersionValidator() throws {
        let validator = ProtocolVersionValidator()
        let context = HTTPValidationContext(
            method: "POST", sessionID: sessionID, supportedProtocolVersions: Set(Version.handshake))
        let unsupported = try #require(validator.validate(
            HTTPRequest(method: "POST", headers: [
                HTTPHeaderName.protocolVersion: "1999-01-01", HTTPHeaderName.sessionID: sessionID,
            ]),
            context: context))
        #expect(unsupported.statusCode == 400)
        #expect(unsupported.headers[HTTPHeaderName.sessionID] == nil)

        let repeated = try #require(validator.validate(
            HTTPRequest(method: "POST", headerFields: [
                (name: HTTPHeaderName.protocolVersion, value: "2026-07-28"),
                (name: HTTPHeaderName.protocolVersion, value: "2026-07-28"),
                (name: HTTPHeaderName.sessionID, value: sessionID),
            ]),
            context: context))
        #expect(repeated.statusCode == 400)
        #expect(repeated.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("A parse error without SessionValidator does not carry the session ID")
    func parseErrorWithoutSessionValidator() async throws {
        let transport = try await startSession(validators: [])
        for body in [Data(), Data("{not json".utf8)] {
            let response = await transport.handleRequest(HTTPRequest(method: "POST", headers: headers, body: body))
            #expect(response.statusCode == 400)
            #expect(response.headers[HTTPHeaderName.sessionID] == nil)
        }
        await transport.disconnect()
    }

    @Test("Stateless header rejections win over a malformed body")
    func statelessHeaderRejectionsBeforeParsing() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        let malformed = Data("{not json".utf8)
        var badAccept = headers
        badAccept[HTTPHeaderName.accept] = "text/plain"
        var badType = headers
        badType[HTTPHeaderName.contentType] = "text/plain"
        var badHost = headers
        badHost[HTTPHeaderName.host] = "other.example"
        var badVersion = headers
        badVersion[HTTPHeaderName.protocolVersion] = "1999-01-01"
        for (requestHeaders, status) in [(badAccept, 406), (badType, 415), (badHost, 421), (badVersion, 400)] {
            let response = await transport.handleRequest(
                HTTPRequest(method: "POST", headers: requestHeaders, body: malformed))
            #expect(response.statusCode == status)
        }
        let unsupported = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: badVersion, body: malformed))
        guard case .data(let body) = unsupported.body,
            case .object(let object) = try JSONDecoder().decode(Value.self, from: body),
            case .object(let error)? = object["error"]
        else {
            Issue.record("Expected a JSON-RPC error body")
            return
        }
        #expect(error["code"] == .int(-32022))
        await transport.disconnect()
    }
}
