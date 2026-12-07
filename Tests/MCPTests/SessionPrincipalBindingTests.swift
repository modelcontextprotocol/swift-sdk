import Foundation
import Testing

@testable import MCP

/// Counts the calls of a `sessionPrincipal` closure.
private actor PrincipalCalls {
    private(set) var count = 0
    func record() { count += 1 }
}

/// Counts the validator runs for requests of one principal.
private actor ValidatorRuns {
    private(set) var count = 0
    func record() { count += 1 }
}

private struct CountingValidator: HTTPRequestValidator {
    let runs: ValidatorRuns
    let principal: String

    func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        if request.value(forHeader: "X-Test-Principal") == principal { await runs.record() }
        return nil
    }
}

@Suite("Stateful HTTP session principal binding")
struct SessionPrincipalBindingTests {
    private static let principalHeader = "X-Test-Principal"

    private static let initializeBody = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
            .utf8)
    private static let notificationBody = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)

    /// The principal is the value of `X-Test-Principal`, or `nil` without one.
    private static let principalFromHeader: StatefulHTTPServerTransport.SessionPrincipal = { request in
        request.value(forHeader: SessionPrincipalBindingTests.principalHeader)
    }

    private func headers(sessionID: String? = nil, principal: String? = nil) -> [String: String] {
        var headers = [
            HTTPHeaderName.accept: "application/json, text/event-stream",
            HTTPHeaderName.contentType: "application/json",
        ]
        headers[HTTPHeaderName.sessionID] = sessionID
        headers[Self.principalHeader] = principal
        return headers
    }

    private func makeTransport(
        validators: [any HTTPRequestValidator] = [SessionValidator()],
        sessionPrincipal: StatefulHTTPServerTransport.SessionPrincipal? = SessionPrincipalBindingTests.principalFromHeader
    ) async throws -> StatefulHTTPServerTransport {
        let transport = StatefulHTTPServerTransport(validators: validators, sessionPrincipal: sessionPrincipal)
        try await transport.connect()
        return transport
    }

    /// Sends `initialize` as `principal` and returns the new session ID.
    private func initialize(_ transport: StatefulHTTPServerTransport, as principal: String?) async throws -> String {
        let response = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: headers(principal: principal), body: Self.initializeBody))
        #expect(response.statusCode == 200)
        return try #require(response.headers[HTTPHeaderName.sessionID])
    }

    private func notify(
        _ transport: StatefulHTTPServerTransport, sessionID: String, as principal: String?
    ) async -> HTTPResponse {
        await transport.handleRequest(
            HTTPRequest(
                method: "POST", headers: headers(sessionID: sessionID, principal: principal),
                body: Self.notificationBody))
    }

    private func expectUnknownSession(_ response: HTTPResponse, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(response.statusCode == 404, sourceLocation: sourceLocation)
        #expect(response.headers[HTTPHeaderName.sessionID] == nil, sourceLocation: sourceLocation)
    }

    @Test("The creating principal keeps using the session")
    func ownerIsAdmitted() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: "alice")

        let posted = await notify(transport, sessionID: sessionID, as: "alice")
        #expect(posted.statusCode == 202)
        #expect(posted.headers[HTTPHeaderName.sessionID] == sessionID)

        let stream = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(stream.statusCode == 200)
        #expect(stream.headers[HTTPHeaderName.sessionID] == sessionID)
        await transport.disconnect()
    }

    @Test("Another principal gets the 404 of an unknown session for POST, GET and DELETE")
    func otherPrincipalIsRefused() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: "alice")

        expectUnknownSession(await notify(transport, sessionID: sessionID, as: "mallory"))
        expectUnknownSession(
            await transport.handleRequest(
                HTTPRequest(method: "GET", headers: headers(sessionID: sessionID, principal: "mallory"))))
        expectUnknownSession(
            await transport.handleRequest(
                HTTPRequest(method: "DELETE", headers: headers(sessionID: sessionID, principal: "mallory"))))
        // A caller without a principal is another principal too.
        expectUnknownSession(await notify(transport, sessionID: sessionID, as: nil))

        // The refused DELETE did not end the session.
        #expect(await notify(transport, sessionID: sessionID, as: "alice").statusCode == 202)
        await transport.disconnect()
    }

    @Test("Another principal cannot resume or replace the owner's streams")
    func otherPrincipalCannotResume() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: "alice")
        let owned = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(owned.statusCode == 200)
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8))
        let eventID = try #require(await transport.storedEventIDs.last)

        var resume = headers(sessionID: sessionID, principal: "mallory")
        resume[HTTPHeaderName.lastEventID] = eventID
        expectUnknownSession(await transport.handleRequest(HTTPRequest(method: "GET", headers: resume)))

        // The owner's stream is still the session's stream: a second GET conflicts.
        let second = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(second.statusCode == 409)
        await transport.disconnect()
    }

    @Test("The refusal is the 404 SessionValidator gives an unknown session")
    func refusalMatchesUnknownSession() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: "alice")
        let refused = await notify(transport, sessionID: sessionID, as: "mallory")
        let unknown = await notify(transport, sessionID: "not-a-session", as: "alice")
        #expect(refused.statusCode == unknown.statusCode)
        #expect(refused.headers == unknown.headers)
        guard case .data(let refusedBody) = refused.body, case .data(let unknownBody) = unknown.body else {
            Issue.record("Expected data bodies")
            return
        }
        // HTTPResponse.error does not sort JSON keys: compare the documents.
        let decoder = JSONDecoder()
        #expect(try decoder.decode(Value.self, from: refusedBody) == decoder.decode(Value.self, from: unknownBody))
        await transport.disconnect()
    }

    @Test("Principals are compared byte for byte")
    func byteExactComparison() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: "user-K")
        // U+212A KELVIN SIGN is canonically equivalent to "K" but another principal.
        expectUnknownSession(await notify(transport, sessionID: sessionID, as: "user-\u{212A}"))
        #expect(await notify(transport, sessionID: sessionID, as: "user-K").statusCode == 202)
        await transport.disconnect()
    }

    @Test("A session created without a principal admits only callers without one")
    func nilPrincipalSession() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: nil)
        #expect(await notify(transport, sessionID: sessionID, as: nil).statusCode == 202)
        expectUnknownSession(await notify(transport, sessionID: sessionID, as: "alice"))
        await transport.disconnect()
    }

    @Test("Without sessionPrincipal any caller that passes the validators uses the session")
    func unboundByDefault() async throws {
        let transport = try await makeTransport(sessionPrincipal: nil)
        let sessionID = try await initialize(transport, as: "alice")
        #expect(await notify(transport, sessionID: sessionID, as: "mallory").statusCode == 202)
        await transport.disconnect()
    }

    @Test("A bound session's ID is not confirmed to callers that were not checked against it")
    func noEchoBeforeTheCheck() async throws {
        let transport = try await makeTransport(validators: [
            AcceptHeaderValidator(mode: .requiresEventStream), SessionValidator(),
        ])
        let sessionID = try await initialize(transport, as: "alice")

        // A validator rejection: the principal is not checked, so no echo.
        var badAccept = headers(sessionID: sessionID, principal: "alice")
        badAccept[HTTPHeaderName.accept] = "application/json"
        let rejected = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: badAccept, body: Self.notificationBody))
        #expect(rejected.statusCode == 406)
        #expect(rejected.headers[HTTPHeaderName.sessionID] == nil)

        // An unsupported method does not use the session: 405 without echo.
        let method = await transport.handleRequest(
            HTTPRequest(method: "PUT", headers: headers(sessionID: sessionID, principal: "mallory")))
        #expect(method.statusCode == 405)
        #expect(method.headers[HTTPHeaderName.sessionID] == nil)

        // A second initialize gets the 404 of an unknown session, from any principal.
        for principal in ["mallory", "alice"] {
            expectUnknownSession(
                await transport.handleRequest(
                    HTTPRequest(
                        method: "POST", headers: headers(sessionID: sessionID, principal: principal),
                        body: Self.initializeBody)))
        }

        // Once admitted, errors still carry the ID.
        let malformed = await transport.handleRequest(
            HTTPRequest(
                method: "POST", headers: headers(sessionID: sessionID, principal: "alice"),
                body: Data("{not json".utf8)))
        #expect(malformed.statusCode == 400)
        #expect(malformed.headers[HTTPHeaderName.sessionID] == sessionID)
        await transport.disconnect()
    }

    @Test("A refused initialize drops the binding with the session")
    func refusedInitializeDropsBinding() async throws {
        let transport = try await makeTransport()
        let first = try await initialize(transport, as: "alice")
        // The server refuses the initialize (for example its initialize hook threw).
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"refused"}}"#.utf8))

        let second = try await initialize(transport, as: "bob")
        #expect(second != first)
        #expect(await notify(transport, sessionID: second, as: "bob").statusCode == 202)
        expectUnknownSession(await notify(transport, sessionID: second, as: "alice"))
        await transport.disconnect()
    }

    @Test("sessionPrincipal runs only for requests the validators accept and that use a bound session")
    func resolverCalls() async throws {
        let calls = PrincipalCalls()
        let transport = try await makeTransport(
            validators: [OriginValidator.localhost(), SessionValidator()],
            sessionPrincipal: { request in
                await calls.record()
                return request.value(forHeader: Self.principalHeader)
            })
        let sessionID = try await initialize(transport, as: "alice")
        #expect(await calls.count == 1)

        var badOrigin = headers(sessionID: sessionID, principal: "alice")
        badOrigin[HTTPHeaderName.origin] = "https://attacker.example"
        let rejected = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: badOrigin, body: Self.notificationBody))
        #expect(rejected.statusCode == 403)
        #expect(await calls.count == 1)

        _ = await transport.handleRequest(
            HTTPRequest(method: "PUT", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(await calls.count == 1)

        #expect(await notify(transport, sessionID: sessionID, as: "alice").statusCode == 202)
        #expect(await calls.count == 2)
        await transport.disconnect()
    }

    // MARK: - Owner operations

    @Test("The owner can send requests, resume its stream and end the session")
    func ownerOperations() async throws {
        let transport = try await makeTransport()
        let sessionID = try await initialize(transport, as: "alice")
        let ping = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)

        expectUnknownSession(
            await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers(sessionID: sessionID, principal: "mallory"), body: ping)))
        let request = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: headers(sessionID: sessionID, principal: "alice"), body: ping))
        #expect(request.statusCode == 200)

        let stream = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(stream.statusCode == 200)
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8))
        let eventID = try #require(await transport.storedEventIDs.last)
        var resume = headers(sessionID: sessionID, principal: "alice")
        resume[HTTPHeaderName.lastEventID] = eventID
        #expect(await transport.handleRequest(HTTPRequest(method: "GET", headers: resume)).statusCode == 200)

        let deleted = await transport.handleRequest(
            HTTPRequest(method: "DELETE", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(deleted.statusCode == 200)
        await transport.disconnect()
    }

    @Test("A second initialize on a bound session is refused without calling sessionPrincipal")
    func secondInitializeSkipsResolver() async throws {
        let calls = PrincipalCalls()
        let transport = try await makeTransport(sessionPrincipal: { request in
            await calls.record()
            return request.value(forHeader: SessionPrincipalBindingTests.principalHeader)
        })
        let sessionID = try await initialize(transport, as: "alice")
        #expect(await calls.count == 1)
        for sessionHeader in [sessionID, nil] {
            expectUnknownSession(
                await transport.handleRequest(
                    HTTPRequest(
                        method: "POST", headers: headers(sessionID: sessionHeader, principal: "alice"),
                        body: Self.initializeBody)))
        }
        #expect(await calls.count == 1)
        await transport.disconnect()
    }

    @Test("Without sessionPrincipal a second initialize still gets 400")
    func secondInitializeUnbound() async throws {
        let transport = try await makeTransport(sessionPrincipal: nil)
        let sessionID = try await initialize(transport, as: "alice")
        let second = await transport.handleRequest(
            HTTPRequest(
                method: "POST", headers: headers(sessionID: sessionID, principal: "alice"),
                body: Self.initializeBody))
        #expect(second.statusCode == 400)
        await transport.disconnect()
    }

    // MARK: - Terminated and dropped sessions

    @Test("A terminated bound session answers every caller as an unknown session")
    func terminatedBoundSession() async throws {
        let calls = PrincipalCalls()
        let transport = try await makeTransport(sessionPrincipal: { request in
            await calls.record()
            return request.value(forHeader: SessionPrincipalBindingTests.principalHeader)
        })
        let sessionID = try await initialize(transport, as: "alice")
        let deleted = await transport.handleRequest(
            HTTPRequest(method: "DELETE", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(deleted.statusCode == 200)
        let callsBefore = await calls.count

        let unknown = await notify(transport, sessionID: "not-a-session", as: "mallory")
        for principal in ["mallory", "alice"] {
            let response = await notify(transport, sessionID: sessionID, as: principal)
            expectUnknownSession(response)
            guard case .data(let body) = response.body, case .data(let unknownBody) = unknown.body else {
                Issue.record("Expected data bodies")
                continue
            }
            let decoder = JSONDecoder()
            #expect(try decoder.decode(Value.self, from: body) == decoder.decode(Value.self, from: unknownBody))
        }
        // A terminated session's requests do not call sessionPrincipal.
        #expect(await calls.count == callsBefore)
        await transport.disconnect()
    }

    @Test("A refused initialize closes the dropped session's streams and forgets its events")
    func refusedInitializeClosesStreams() async throws {
        let transport = try await makeTransport()
        let first = try await initialize(transport, as: "alice")
        let stream = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: headers(sessionID: first, principal: "alice")))
        #expect(stream.statusCode == 200)
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8))
        #expect(await transport.storedEventIDs.isEmpty == false)

        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"refused"}}"#.utf8))
        #expect(await transport.storedEventIDs.isEmpty)

        // The next session opens its own GET stream: the dropped one is gone.
        let second = try await initialize(transport, as: "bob")
        let bobStream = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: headers(sessionID: second, principal: "bob")))
        #expect(bobStream.statusCode == 200)
        await transport.disconnect()
    }

    // MARK: - A sessionPrincipal that suspends

    @Test("A request whose session ends while sessionPrincipal suspends gets the unknown-session 404",
        .timeLimit(.minutes(1)))
    func terminationWhilePrincipalSuspends() async throws {
        let gate = ValidationGate()
        let transport = try await makeTransport(sessionPrincipal: { request in
            if request.value(forHeader: "X-Slow") != nil { await gate.wait() }
            return request.value(forHeader: SessionPrincipalBindingTests.principalHeader)
        })
        let sessionID = try await initialize(transport, as: "alice")

        var slow = headers(sessionID: sessionID, principal: "alice")
        slow["X-Slow"] = "1"
        let post = Task {
            await transport.handleRequest(HTTPRequest(method: "POST", headers: slow, body: Self.notificationBody))
        }
        #expect(await eventually { await gate.arrivals == 1 })
        let deleted = await transport.handleRequest(
            HTTPRequest(method: "DELETE", headers: headers(sessionID: sessionID, principal: "alice")))
        #expect(deleted.statusCode == 200)

        await gate.open()
        expectUnknownSession(await post.value)
        await transport.disconnect()
    }

    @Test("Two principals initializing while sessionPrincipal suspends create one session, bound to the first",
        .timeLimit(.minutes(1)))
    func concurrentInitialize() async throws {
        let gate = ValidationGate()
        let runs = ValidatorRuns()
        let transport = try await makeTransport(
            validators: [CountingValidator(runs: runs, principal: "mallory"), SessionValidator()],
            sessionPrincipal: { request in
            let principal = request.value(forHeader: SessionPrincipalBindingTests.principalHeader)
            if principal == "mallory" { await gate.wait() }
            return principal
        })

        let mallory = Task {
            await transport.handleRequest(
                HTTPRequest(method: "POST", headers: headers(principal: "mallory"), body: Self.initializeBody))
        }
        #expect(await eventually { await gate.arrivals == 1 })
        let sessionID = try await initialize(transport, as: "alice")

        await gate.open()
        // The session changed while mallory's lookup was suspended: its
        // validators ran again against alice's session, which refused it.
        expectUnknownSession(await mallory.value)
        #expect(await runs.count == 2)
        #expect(await gate.arrivals == 1)
        #expect(await notify(transport, sessionID: sessionID, as: "alice").statusCode == 202)
        await transport.disconnect()
    }
}
