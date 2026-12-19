import Foundation
import Logging
import Testing

@testable import MCP

// Gating stateless requests (2026-07-28), the versions a server serves,
// error text sent to peers, and the stateful and stateless HTTP transports'
// handling of requests that do not belong to them.

private let meta =
    #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"NAME","version":"1"}}"#

private func call(id: Int, client: String = "c") -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"echo",\#(meta.replacingOccurrences(of: "NAME", with: client))}}"#
}

private actor Calls {
    var count = 0
    var clients: [String?] = []
    func record(_ client: String?) {
        count += 1
        clients.append(client)
    }
}

private func makeServer(
    _ calls: Calls,
    configuration: Server.Configuration = .default,
    admissionCheck: Server.AdmissionCheck? = nil
) async -> Server {
    let server = Server(
        info: .init(name: "gated", version: "1"), capabilities: .init(tools: .init()), configuration: configuration,
        admissionCheck: admissionCheck)
    await server.setHandler(for: CallTool.self) { _, context in
        await calls.record(context.clientInfo?.name)
        return .init(content: [])
    }
    return server
}

/// Sends `message` through `transport` and returns the next reply.
private func exchange(_ transport: MockTransport, _ message: String) async throws -> Value {
    let before = await transport.sentData.count
    await transport.queue(data: Data(message.utf8))
    let deadline = ContinuousClock.now + .seconds(30)
    while await transport.sentData.count <= before {
        guard ContinuousClock.now < deadline else {
            Issue.record("No reply to \(message)")
            return .null
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    return try JSONDecoder().decode(Value.self, from: await transport.sentData[before])
}

@Suite("Stateless request gating")
struct StatelessGatingTests {
    @Test("An admission check runs before each stateless request and can refuse it")
    func admissionCheckGatesStateless() async throws {
        let calls = Calls()
        let server = await makeServer(calls) { context in
            #expect(context.isStateless == true)
            guard context.clientInfo?.name == "allowed" else {
                throw MCPError.invalidRequest("This client is not allowed")
            }
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let refused = try await exchange(transport, call(id: 3, client: "other"))
        expectWire(refused, matches: try wireJSON(#"{"id":3,"error":{"code":-32600}}"#))
        #expect(refused.objectValue?["error"]?.objectValue?["message"]?.stringValue?.contains("not allowed") == true)
        let discover = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":2,"method":"server/discover","params":{\#(meta.replacingOccurrences(of: "NAME", with: "other"))}}"#)
        expectWire(discover, matches: try wireJSON(#"{"id":2,"error":{"code":-32600}}"#))
        let allowed = try await exchange(transport, call(id: 4, client: "allowed"))
        expectWire(allowed, matches: try wireJSON(#"{"id":4,"result":{"content":[]}}"#))
        #expect(await calls.clients == ["allowed"])
    }

    @Test("An admission check gates initialize with its parameters, runs before custom Initialize handlers, and skips initialized session requests")
    func admissionCheckInitializeAndSession() async throws {
        struct PlainError: Error, LocalizedError {
            var errorDescription: String? { "plain refusal" }
        }
        actor Seen {
            var methods: [String] = []
            var clients: [String?] = []
            var hadSampling: [Bool] = []
            func record(_ context: Server.HandlerContext) {
                methods.append(context.method)
                clients.append(context.clientInfo?.name)
                hadSampling.append(context.clientCapabilities?.sampling != nil)
            }
        }

        // 1. Built-in initialize: MCPError keeps its code; non-MCPError maps to -32600;
        //    later requests of the initialized session skip the admission check.
        let seen = Seen()
        let calls = Calls()
        let server = await makeServer(calls) { context in
            await seen.record(context)
            switch context.clientInfo?.name {
            case "mcp-refused":
                throw MCPError.invalidParams("bad client")
            case "plain-refused":
                throw PlainError()
            default:
                return
            }
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        func initMessage(id: Int, client: String) -> String {
            #"{"jsonrpc":"2.0","id":\#(id),"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"sampling":{}},"clientInfo":{"name":"\#(client)","version":"1"}}}"#
        }

        let mcpRefused = try await exchange(transport, initMessage(id: 1, client: "mcp-refused"))
        expectWire(mcpRefused, matches: try wireJSON(#"{"id":1,"error":{"code":-32602}}"#))

        let plainRefused = try await exchange(transport, initMessage(id: 2, client: "plain-refused"))
        expectWire(plainRefused, matches: try wireJSON(#"{"id":2,"error":{"code":-32600}}"#))
        #expect(plainRefused.objectValue?["error"]?.objectValue?["message"]?.stringValue?.contains("plain refusal") == true)

        let ok = try await exchange(transport, initMessage(id: 3, client: "ok-client"))
        #expect(ok.objectValue?["result"] != nil)

        // Subsequent handshake request on the initialized session does NOT re-run admissionCheck.
        let sessionCall = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo"}}"#)
        #expect(sessionCall.objectValue?["result"] != nil)
        #expect(await seen.methods == ["initialize", "initialize", "initialize"])
        #expect(await seen.clients == ["mcp-refused", "plain-refused", "ok-client"])
        #expect(await seen.hadSampling == [true, true, true])
        #expect(await calls.count == 1)

        // 2. An application Initialize handler is still gated by admissionCheck, and
        // once it succeeds, follow-up session requests inherit session state and skip admissionCheck.
        let customHandlerRan = Calls()
        let customToolCalls = Calls()
        let customSeen = Seen()
        let customServer = Server(
            info: .init(name: "custom", version: "1"),
            capabilities: .init(tools: .init()),
            admissionCheck: { context in
                await customSeen.record(context)
                guard context.clientInfo?.name == "allowed" else {
                    throw MCPError.invalidRequest("Blocked before custom initialize")
                }
            })
        await customServer.setHandler(for: Initialize.self) { params, _ in
            await customHandlerRan.record(params.clientInfo.name)
            return .init(
                protocolVersion: params.protocolVersion,
                capabilities: .init(tools: .init()),
                serverInfo: .init(name: "custom", version: "1"))
        }
        await customServer.setHandler(for: CallTool.self) { _, context in
            await customToolCalls.record(context.clientInfo?.name)
            return .init(content: [.text("ok")])
        }
        let customTransport = MockTransport()
        try await customServer.start(transport: customTransport)
        defer { Task { await customServer.stop() } }

        let customRefused = try await exchange(customTransport, initMessage(id: 10, client: "blocked"))
        expectWire(customRefused, matches: try wireJSON(#"{"id":10,"error":{"code":-32600}}"#))
        #expect(await customHandlerRan.count == 0)

        let customAllowed = try await exchange(customTransport, initMessage(id: 11, client: "allowed"))
        #expect(customAllowed.objectValue?["result"] != nil)
        #expect(await customHandlerRan.clients == ["allowed"])

        let customSessionCall = try await exchange(
            customTransport, #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"echo"}}"#)
        #expect(customSessionCall.objectValue?["result"] != nil)
        #expect(await customToolCalls.clients == ["allowed"])
        #expect(await customSeen.methods == ["initialize", "initialize"])
    }

    @Test("Cancelled or restarted initialize does not poison session initialization state")
    func cancelledOrRestartedInitializeDoesNotPoisonSession() async throws {
        // 1. A cancelled `initialize` (cancelled while suspended in admissionCheck) must not set isInitialized.
        let (enteredCheck, signalEntered) = AsyncStream<Void>.makeStream()
        let (cancelledCheck, signalCancelled) = AsyncStream<Void>.makeStream()
        let (releaseCheck, signalRelease) = AsyncStream<Void>.makeStream()
        let (finishedCheck, signalFinished) = AsyncStream<Void>.makeStream()
        actor Gate {
            var armed = true
            func consumeFirst() -> Bool {
                guard armed else { return false }
                armed = false
                return true
            }
        }
        let gate = Gate()
        let calls = Calls()
        let server = await makeServer(calls) { context in
            if context.method == Initialize.name, await gate.consumeFirst() {
                defer {
                    signalFinished.yield()
                    signalFinished.finish()
                }
                await withTaskCancellationHandler {
                    signalEntered.yield()
                    signalEntered.finish()
                    for await _ in releaseCheck { break }
                } onCancel: {
                    signalCancelled.yield()
                    signalCancelled.finish()
                }
                return
            }
            guard context.clientInfo?.name == "allowed" else {
                throw MCPError.invalidRequest("Admission required")
            }
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        await transport.queue(
            data: Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"cancelled-client","version":"1"}}}"#
                    .utf8))
        for await _ in enteredCheck { break }
        await transport.queue(
            data: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#.utf8))
        for await _ in cancelledCheck { break }
        signalRelease.yield()
        signalRelease.finish()
        for await _ in finishedCheck { break }

        let afterCancelledInit = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo"}}"#)
        expectWire(afterCancelledInit, matches: try wireJSON(#"{"id":2,"error":{"code":-32600}}"#))
        #expect(await calls.count == 0)

        // 2. After an initialized server stops and starts again on a new transport,
        // `isInitialized` is reset so uninitialized requests are gated again.
        let allowedInit = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"allowed","version":"1"}}}"#)
        #expect(allowedInit.objectValue?["result"] != nil)
        let firstSessionCall = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo"}}"#)
        #expect(firstSessionCall.objectValue?["result"] != nil)
        #expect(await calls.count == 1)

        await server.stop()

        let restartedTransport = MockTransport()
        try await server.start(transport: restartedTransport)
        let uninitializedAfterRestart = try await exchange(
            restartedTransport, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo"}}"#)
        expectWire(uninitializedAfterRestart, matches: try wireJSON(#"{"id":5,"error":{"code":-32600}}"#))
        #expect(await calls.count == 1)
    }

    @Test("An admission check gates uninitialized handshake requests on non-strict servers and uninitialized pings")
    func admissionCheckGatesUninitializedHandshakeRequests() async throws {
        actor Seen {
            var methods: [String] = []
            func record(_ method: String) { methods.append(method) }
        }
        let seen = Seen()
        let calls = Calls()
        let server = await makeServer(calls) { context in
            await seen.record(context.method)
            guard context.clientInfo?.name == "allowed" else {
                throw MCPError.invalidRequest("Admission required")
            }
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        // 1. Handshake request before `initialize` on default non-strict server must still be gated.
        let beforeInit = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo"}}"#)
        expectWire(beforeInit, matches: try wireJSON(#"{"id":1,"error":{"code":-32600}}"#))
        #expect(await calls.count == 0)

        // 2. Rejected `initialize` leaves the server uninitialized, so follow-up requests stay gated.
        let deniedInit = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"denied","version":"1"}}}"#)
        expectWire(deniedInit, matches: try wireJSON(#"{"id":2,"error":{"code":-32600}}"#))

        let afterDeniedInit = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo"}}"#)
        expectWire(afterDeniedInit, matches: try wireJSON(#"{"id":3,"error":{"code":-32600}}"#))
        #expect(await calls.count == 0)

        // 3. Once `initialize` succeeds, subsequent session requests skip admissionCheck.
        let allowedInit = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":4,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"allowed","version":"1"}}}"#)
        #expect(allowedInit.objectValue?["result"] != nil)

        let afterAllowedInit = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo"}}"#)
        #expect(afterAllowedInit.objectValue?["result"] != nil)
        #expect(await calls.count == 1)
        #expect(await seen.methods == ["tools/call", "initialize", "tools/call", "initialize"])

        // 4. Even on a strict server, uninitialized `ping` is gated by admissionCheck.
        let strictSeen = Seen()
        let strictServer = await makeServer(Calls(), configuration: .strict) { context in
            await strictSeen.record(context.method)
            throw MCPError.invalidRequest("Ping denied before init")
        }
        let strictTransport = MockTransport()
        try await strictServer.start(transport: strictTransport)
        defer { Task { await strictServer.stop() } }

        let pingReply = try await exchange(strictTransport, #"{"jsonrpc":"2.0","id":6,"method":"ping"}"#)
        expectWire(pingReply, matches: try wireJSON(#"{"id":6,"error":{"code":-32600}}"#))
        #expect(await strictSeen.methods == ["ping"])
    }

    @Test("A rejected 2026-07-28 request does not disarm strict pre-initialize notification gating")
    func rejectedStatelessRequestDoesNotEnableNotifications() async throws {
        let notifications = Calls()
        let calls = Calls()
        let server = await makeServer(calls, configuration: .strict) { context in
            guard context.clientInfo?.name == "allowed" else {
                throw MCPError.invalidRequest("Admission required")
            }
        }
        await server.addNotificationHandler(for: RootsListChangedNotification.self) { _ in
            await notifications.record(nil)
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let denied = try await exchange(transport, call(id: 1, client: "denied"))
        expectWire(denied, matches: try wireJSON(#"{"id":1,"error":{"code":-32600}}"#))
        #expect(await calls.count == 0)

        // A notification sent after the rejected stateless request must still be ignored.
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}"#.utf8))
        let barrier1 = try await exchange(transport, #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        expectWire(barrier1, matches: try wireJSON(#"{"id":2,"error":{"code":-32600}}"#))
        #expect(await notifications.count == 0)

        // Once a stateless request passes admissionCheck, subsequent notifications are delivered.
        let allowed = try await exchange(transport, call(id: 3, client: "allowed"))
        expectWire(allowed, matches: try wireJSON(#"{"id":3,"result":{}}"#))
        #expect(await calls.count == 1)

        await transport.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/roots/list_changed"}"#.utf8))
        let barrier2 = try await exchange(transport, call(id: 4, client: "allowed"))
        expectWire(barrier2, matches: try wireJSON(#"{"id":4,"result":{}}"#))
        #expect(await eventually { await notifications.count == 1 })
    }

    @Test("Without an admission check stateless requests are served")
    func servedWithoutHooks() async throws {
        let calls = Calls()
        let server = await makeServer(calls, configuration: .strict)
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let reply = try await exchange(transport, call(id: 5))
        expectWire(reply, matches: try wireJSON(#"{"id":5,"result":{}}"#))
        #expect(await calls.count == 1)
    }

    @Test("A handshake revision in _meta that the server does not serve is -32022")
    func unservedHandshakeRevision() async throws {
        let calls = Calls()
        let server = await makeServer(
            calls, configuration: .init(protocolVersions: ["2026-07-28", "2025-11-25"]))
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let reply = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"echo","_meta":{"io.modelcontextprotocol/protocolVersion":"2025-06-18"}}}"#
        )
        expectWire(reply, matches: try wireJSON(#"{"id":6,"error":{"code":-32022,"data":{"requested":"2025-06-18"}}}"#))
    }

    @Test("A server without handshake revisions refuses initialize and handshake requests")
    func noHandshakeRevisions() async throws {
        let calls = Calls()
        let server = await makeServer(calls, configuration: .init(protocolVersions: ["2026-07-28"]))
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let initialize = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":7,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
        )
        expectWire(initialize, matches: try wireJSON(#"{"id":7,"error":{"code":-32022}}"#))
        let handshake = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"echo","_meta":{"io.modelcontextprotocol/protocolVersion":"2025-11-25"}}}"#
        )
        expectWire(handshake, matches: try wireJSON(#"{"id":8,"error":{"code":-32022}}"#))
        #expect(await calls.count == 0)
    }

    @Test(
        "A server without handshake revisions answers a request without a _meta version with -32602",
        arguments: [
            #"{"jsonrpc":"2.0","id":9,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"tools/list","params":{}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/clientCapabilities":{}}}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"echo"}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"server/discover","params":{}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"subscriptions/listen","params":{"notifications":{}}}"#,
        ])
    func missingMetaVersion(_ message: String) async throws {
        let calls = Calls()
        let server = await makeServer(calls, configuration: .init(protocolVersions: ["2026-07-28"]))
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let reply = try await exchange(transport, message)
        expectWire(
            reply,
            matches: try wireJSON(#"{"id":9,"error":{"code":-32602,"data":{"supported":["2026-07-28"]}}}"#))
        #expect(await calls.count == 0)
    }

    @Test("A dual-era server keeps reading a request without a _meta version as the handshake era")
    func missingMetaVersionDualEra() async throws {
        let calls = Calls()
        let server = await makeServer(calls)
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let discover = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":10,"method":"server/discover","params":{}}"#)
        expectWire(discover, matches: try wireJSON(#"{"id":10,"error":{"code":-32601}}"#))
        let call = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"echo"}}"#)
        #expect(call.objectValue?["result"] != nil)
    }

    @Test(
        "The stateless HTTP transport lists the server's versions in -32022",
        arguments: ["2025-11-25", "2099-01-01"])
    func transportListsServedVersions(_ version: String) async throws {
        let calls = Calls()
        let server = await makeServer(calls, configuration: .init(protocolVersions: ["2026-07-28"]))
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json", "Accept": "application/json",
                    HTTPHeaderName.protocolVersion: version,
                ],
                body: Data(#"{"jsonrpc":"2.0","id":15,"method":"tools/list","params":{}}"#.utf8)))
        #expect(response.statusCode == 400)
        let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        let error = body.objectValue?["error"]?.objectValue
        #expect(error?["code"] == -32022)
        #expect(error?["data"]?.objectValue?["supported"] == ["2026-07-28"])
    }

    @Test("Over HTTP without a version header, a missing _meta version is 400 on a stateless-only server")
    func missingMetaVersionHTTP() async throws {
        let calls = Calls()
        let server = await makeServer(calls, configuration: .init(protocolVersions: ["2026-07-28"]))
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST", headers: ["Content-Type": "application/json", "Accept": "application/json"],
                body: Data(#"{"jsonrpc":"2.0","id":12,"method":"tools/list","params":{}}"#.utf8)))
        #expect(response.statusCode == 400)
        let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        expectWire(
            body, matches: try wireJSON(#"{"id":12,"error":{"code":-32602,"data":{"supported":["2026-07-28"]}}}"#))
    }

    @Test(
        "A progressToken that is not a string or an integer is -32602 in both eras",
        arguments: ["null", "true", "{}", "[]", "1.5"], [true, false])
    func invalidProgressToken(_ token: String, stateless: Bool) async throws {
        let calls = Calls()
        let server = await makeServer(calls)
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let envelope =
            stateless
            ? #","io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}"#
            : ""
        let reply = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"echo","_meta":{"progressToken":\#(token)\#(envelope)}}}"#
        )
        expectWire(reply, matches: try wireJSON(#"{"id":13,"error":{"code":-32602}}"#))
        #expect(await calls.count == 0)
    }

    @Test("A string or integer progressToken is served", arguments: [#""t""#, "7"])
    func validProgressToken(_ token: String) async throws {
        let calls = Calls()
        let server = await makeServer(calls)
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let reply = try await exchange(
            transport,
            #"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"echo","_meta":{"progressToken":\#(token)}}}"#
        )
        #expect(reply.objectValue?["result"] != nil)
        #expect(await calls.count == 1)
    }

    @Test("Undecodable parameters name the member, not Swift types")
    func decodingErrorsAreSanitized() async throws {
        let calls = Calls()
        let server = await makeServer(calls)
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let reply = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"arguments":{}}}"#)
        let message = try #require(reply.objectValue?["error"]?.objectValue?["message"]?.stringValue)
        #expect(message == "Invalid params: Invalid params for tools/call: missing params.name")
        for leaked in ["CodingKeys", "Swift", "Parameters", "debugDescription"] {
            #expect(!message.contains(leaked))
        }
        let typed = try await exchange(
            transport, #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":7}}"#)
        #expect(
            typed.objectValue?["error"]?.objectValue?["message"]?.stringValue
                == "Invalid params: Invalid params for tools/call: wrong type at params.name")
    }

    @Test(
        "A request refused for an undeclared capability warns once, only when a handler is registered",
        arguments: [(true, 1), (false, 0)])
    func undeclaredCapabilityWarning(registersHandler: Bool, expectedWarnings: Int) async throws {
        let log = CapturingLogHandler()
        let server = Server(info: .init(name: "undeclared", version: "1"), capabilities: [])
        if registersHandler {
            await server.setHandler(for: CallTool.self) { _, _ in .init(content: []) }
        }
        let transport = MockTransport(logger: Logger(label: "test") { _ in log })
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        for id in [1, 2] {
            let reply = try await exchange(transport, call(id: id))
            #expect(reply.objectValue?["error"]?.objectValue?["code"]?.intValue == -32601)
        }
        #expect(log.messages.count == expectedWarnings)
        #expect(log.messages.allSatisfy { $0.hasPrefix("tools/call has a handler") })
    }

    @Test("A request refused for an undeclared capability warns once for a high-level registration and stops after removal")
    func undeclaredCapabilityWarningForHighLevelRegistration() async throws {
        let log = CapturingLogHandler()
        let server = Server(info: .init(name: "undeclared", version: "1"), capabilities: [])
        let registration = await server.addTool(
            Tool(name: "echo", description: nil)
        ) { _, _ in .init(content: []) }

        let transport1 = MockTransport(logger: Logger(label: "test") { _ in log })
        try await server.start(transport: transport1)
        for id in [1, 2] {
            let reply = try await exchange(transport1, call(id: id))
            #expect(reply.objectValue?["error"]?.objectValue?["code"]?.intValue == -32601)
        }
        await server.stop()
        try #require(log.messages.count == 1)
        #expect(log.messages[0].hasPrefix("tools/call has a handler"))

        await registration.remove()
        let transport2 = MockTransport(logger: Logger(label: "test") { _ in log })
        try await server.start(transport: transport2)
        let reply = try await exchange(transport2, call(id: 3))
        #expect(reply.objectValue?["error"]?.objectValue?["code"]?.intValue == -32601)
        await server.stop()
        #expect(log.messages.count == 1)
    }

    @Test("The undeclared capability warning is logged again on the next connection")
    func undeclaredCapabilityWarningPerConnection() async throws {
        let log = CapturingLogHandler()
        let server = Server(info: .init(name: "undeclared", version: "1"), capabilities: [])
        await server.setHandler(for: CallTool.self) { _, _ in .init(content: []) }
        for _ in 0..<2 {
            let transport = MockTransport(logger: Logger(label: "test") { _ in log })
            try await server.start(transport: transport)
            _ = try await exchange(transport, call(id: 1))
            await server.stop()
        }
        #expect(log.messages.count == 2)
    }

    @Test("A server/discover result with unknown cache hints still decodes")
    func lenientDiscoverResult() throws {
        let json = #"{"supportedVersions":["2026-07-28"],"capabilities":{},"ttlMs":"x","cacheScope":"team"}"#
        let result = try JSONDecoder().decode(DiscoverServer.Result.self, from: Data(json.utf8))
        #expect(result.timeToLive == nil)
        #expect(result.cacheScope == "team")
    }
}

// MARK: - HTTP

private func post(
    _ body: String, sessionID: String? = nil, version: String? = nil, origin: String? = nil,
    accept: String = "application/json, text/event-stream", authorization: String? = nil
) -> HTTPRequest {
    var headers = ["Content-Type": "application/json", "Accept": accept]
    if let sessionID { headers[HTTPHeaderName.sessionID] = sessionID }
    if let version {
        headers[HTTPHeaderName.protocolVersion] = version
        // The standard request headers of 2026-07-28 (SEP-2243).
        if let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
            let method = object["method"] as? String
        {
            headers["Mcp-Method"] = method
            if let name = (object["params"] as? [String: Any])?["name"] as? String {
                headers["Mcp-Name"] = name
            }
        }
    }
    if let origin { headers["Origin"] = origin }
    if let authorization { headers[HTTPHeaderName.authorization] = authorization }
    return HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8), path: "/mcp")
}

private func json(_ response: HTTPResponse) throws -> Value {
    try JSONDecoder().decode(Value.self, from: #require(response.bodyData))
}

private let initialize =
    #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#

/// The next message the transport hands to the server; fails after 30 seconds.
private func nextIncoming(_ iterator: inout AsyncThrowingStream<Data, Swift.Error>.Iterator) async throws -> Value {
    let timeout = Task {
        try await Task.sleep(for: .seconds(30))
        Issue.record("No message reached the server")
    }
    defer { timeout.cancel() }
    let data = try #require(try await iterator.next())
    return try JSONDecoder().decode(Value.self, from: data)
}

/// The result of `task`, or `nil` with a recorded issue when it has not
/// finished after 30 seconds (the task is then cancelled).
private func resultInTime<T: Sendable, Failure: Error>(
    of task: Task<T, Failure>
) async -> Result<T, Failure>? {
    let timer = Task { () -> Bool in
        guard (try? await Task.sleep(for: .seconds(30))) != nil else { return false }
        task.cancel()
        return true
    }
    let result = await task.result
    timer.cancel()
    if await timer.value {
        Issue.record("Not finished within 30 seconds")
        return nil
    }
    return result
}

private actor CancellationObserved {
    var didStart = false
    var didCancel = false
    func started() { didStart = true }
    func cancelled() { didCancel = true }
}

/// Waits up to 30 seconds for `condition`.
private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while await !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Condition not met within 30 seconds")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// Answers every request with 418 and the context's supported versions, newest first.
private struct SupportedVersionsEcho: HTTPRequestValidator {
    func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        .data(Data(context.supportedProtocolVersions.sorted(by: >).joined(separator: ",").utf8), statusCode: 418)
    }
}

@Suite("Stateful transport and stateless requests")
struct StatefulStatelessBoundaryTests {
    @Test("A stateless version in _meta alone is -32022 on a session")
    func metaOnlyStatelessVersion() async throws {
        let transport = StatefulHTTPServerTransport(validators: [])
        try await transport.connect()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let initResponse = await transport.handleRequest(post(initialize))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
        _ = try await nextIncoming(&incoming)

        let response = await transport.handleRequest(
            post(call(id: 1), sessionID: sessionID, version: "2025-11-25"))
        #expect(response.statusCode == 400)
        expectWire(try json(response), matches: try wireJSON(#"{"id":1,"error":{"code":-32022}}"#))
        #expect(response.headers[HTTPHeaderName.sessionID] == sessionID)

        // A requester that does not hold the session does not learn it.
        let stranger = await transport.handleRequest(post(call(id: 2), version: "2026-07-28"))
        #expect(stranger.statusCode == 400)
        #expect(stranger.headers[HTTPHeaderName.sessionID] == nil)
    }

    @Test("An empty _meta version on a session reaches the server and is -32602")
    func emptyMetaVersion() async throws {
        let server = Server(info: .init(name: "empty", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: []) }
        let transport = StatefulHTTPServerTransport(validators: [])
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let initResponse = await transport.handleRequest(post(initialize))
        let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])

        let body =
            #"{"jsonrpc":"2.0","id":"e","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        let response = await transport.handleRequest(post(body, sessionID: sessionID, version: "2025-11-25"))
        guard case .stream(let stream) = response.body else {
            Issue.record("Expected the request to reach the server, got \(response.statusCode)")
            return
        }
        let reply = Task { () throws -> String in
            var text = ""
            for try await chunk in stream {
                text += String(decoding: chunk, as: UTF8.self)
                if text.contains(#""id":"e""#) { break }
            }
            return text
        }
        let text = try #require(await resultInTime(of: reply)).get()
        let line = try #require(text.split(separator: "\n").first { $0.contains(#""id":"e""#) })
        let message = try JSONDecoder().decode(Value.self, from: Data(line.dropFirst("data: ".count).utf8))
        expectWire(message, matches: try wireJSON(#"{"id":"e","error":{"code":-32602}}"#))
    }

    @Test("A stateless request still goes through the origin check")
    func statelessRequestIsValidated() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [OriginValidator.localhost()])
        try await transport.connect()
        defer { Task { await transport.disconnect() } }

        let response = await transport.handleRequest(
            post(call(id: 3), version: "2026-07-28", origin: "https://attacker.example"))
        #expect(response.statusCode == 403)
    }

    @Test("A stateless request is validated against the handshake revisions")
    func statelessRequestContextVersions() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [SupportedVersionsEcho()])
        try await transport.connect()
        defer { Task { await transport.disconnect() } }

        let response = await transport.handleRequest(post(call(id: 4), version: "2026-07-28"))
        #expect(response.statusCode == 418)
        let echoed = response.bodyData.map { String(decoding: $0, as: UTF8.self) }
        #expect(echoed == Version.handshake.joined(separator: ","))
    }

    @Test("A refused initialize leaves no session")
    func refusedInitializeDropsSession() async throws {
        let transport = StatefulHTTPServerTransport(
            validators: [SessionValidator()])
        try await transport.connect()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let first = await transport.handleRequest(post(initialize))
        let sessionID = try #require(first.headers[HTTPHeaderName.sessionID])
        _ = try await nextIncoming(&incoming)
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":"init","error":{"code":-32600,"message":"This client is not allowed"}}"#.utf8))

        let after = await transport.handleRequest(
            post(#"{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{}}"#, sessionID: sessionID))
        #expect(after.statusCode == 400)

        let again = await transport.handleRequest(post(initialize))
        #expect(again.statusCode == 200)
        #expect(again.headers[HTTPHeaderName.sessionID] != nil)
        #expect(again.headers[HTTPHeaderName.sessionID] != sessionID)
    }
}

@Suite("Stateless transport exchanges")
struct StatelessTransportExchangeTests {
    private func makeTransport(_ validators: [any HTTPRequestValidator] = []) async throws
        -> StatelessHTTPServerTransport
    {
        let transport = StatelessHTTPServerTransport(
            validators: validators)
        try await transport.connect()
        return transport
    }

    @Test("notifications/cancelled reaches the request with the same id and Authorization")
    func cancellationNeedsMatchingAuthorization() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let pending = Task { await transport.handleRequest(post(call(id: 1), version: "2026-07-28", authorization: "Bearer a")) }
        let forwarded = try await nextIncoming(&incoming)
        let internalID = try #require(forwarded.objectValue?["id"]?.stringValue)

        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#
        // Another client, and an unauthenticated one, cannot cancel it.
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer b")).statusCode == 202)
        #expect(await transport.handleRequest(post(cancel)).statusCode == 202)
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer a")).statusCode == 202)

        let delivered = try await nextIncoming(&incoming)
        #expect(delivered.objectValue?["method"]?.stringValue == "notifications/cancelled")
        #expect(delivered.objectValue?["params"]?.objectValue?["requestId"]?.stringValue == internalID)
        pending.cancel()
    }

    @Test("notifications/cancelled names a request by its id's scalars, not a canonically equivalent id")
    func cancellationMatchesIDScalars() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        // The id U+00E9; the cancellation names e with U+0301.
        let request = call(id: 1).replacingOccurrences(of: #""id":1"#, with: #""id":"\u00e9""#)
        let pending = Task {
            await transport.handleRequest(
                post(request, version: "2026-07-28", accept: "application/json", authorization: "Bearer a"))
        }
        let forwarded = try await nextIncoming(&incoming)
        let internalID = try #require(forwarded.objectValue?["id"]?.stringValue)

        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"e\u0301"}}"#
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer a")).statusCode == 202)

        // The request is still in flight: the server's answer reaches it.
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[]}}"#.utf8))
        let response = try #require(await resultInTime(of: pending)).get()
        #expect(response.statusCode == 200)
        let body = try #require(response.bodyData)
        #expect(body.range(of: Data(#""id":"\#u{E9}""#.utf8)) != nil)
    }

    @Test("Cancelling a pending JSON reply cancels the request in the server")
    func adapterCancellationAbandonsRequest() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let pending = Task {
            await transport.handleRequest(post(call(id: 2), version: "2026-07-28", accept: "application/json"))
        }
        let forwarded = try await nextIncoming(&incoming)
        let internalID = try #require(forwarded.objectValue?["id"]?.stringValue)
        pending.cancel()

        let cancelled = try await nextIncoming(&incoming)
        #expect(cancelled.objectValue?["params"]?.objectValue?["requestId"]?.stringValue == internalID)
        #expect(await pending.value.statusCode == 503)
    }

    @Test("An honored notifications/cancelled ends a JSON exchange with 202")
    func cancellationEndsJSONExchange() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let pending = Task {
            await transport.handleRequest(
                post(call(id: 4), version: "2026-07-28", accept: "application/json", authorization: "Bearer a"))
        }
        let forwarded = try await nextIncoming(&incoming)
        let internalID = try #require(forwarded.objectValue?["id"]?.stringValue)

        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":4}}"#
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer a")).statusCode == 202)
        let response = try #require(await resultInTime(of: pending)).get()
        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)

        // The server is told once; a late response for the request is dropped.
        let delivered = try await nextIncoming(&incoming)
        #expect(delivered.objectValue?["params"]?.objectValue?["requestId"]?.stringValue == internalID)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[]}}"#.utf8))
    }

    @Test("An honored notifications/cancelled ends an SSE exchange's stream normally")
    func cancellationEndsSSEExchange() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let pending = Task {
            await transport.handleRequest(post(call(id: 5), version: "2026-07-28", authorization: "Bearer a"))
        }
        let forwarded = try await nextIncoming(&incoming)
        let internalID = try #require(forwarded.objectValue?["id"]?.stringValue)
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"x"}}"#.utf8),
            options: TransportSendOptions(relatedRequestID: .string(internalID)))
        guard case .stream(let stream) = await pending.value.body else {
            Issue.record("Expected an SSE stream")
            return
        }

        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":5}}"#
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer a")).statusCode == 202)
        let reader = Task {
            var text = ""
            for try await chunk in stream { text += String(decoding: chunk, as: UTF8.self) }
            return text
        }
        let text = try #require(await resultInTime(of: reader)).get()
        #expect(text.contains("notifications/message"))
        #expect(!text.contains(#""result""#))
    }

    @Test("notifications/cancelled matches the id by value, not by its text")
    func cancellationMatchesIDType() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let number = Task { await transport.handleRequest(post(call(id: 1), version: "2026-07-28", authorization: "Bearer a")) }
        let numberID = try #require(try await nextIncoming(&incoming).objectValue?["id"]?.stringValue)
        let string = Task {
            await transport.handleRequest(
                post(call(id: 1).replacingOccurrences(of: #""id":1"#, with: #""id":"1""#),
                    version: "2026-07-28", authorization: "Bearer a"))
        }
        let stringID = try #require(try await nextIncoming(&incoming).objectValue?["id"]?.stringValue)
        defer {
            number.cancel()
            string.cancel()
        }

        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer a")).statusCode == 202)
        #expect(try #require(await resultInTime(of: number)).get().statusCode == 202)
        let delivered = try await nextIncoming(&incoming)
        #expect(delivered.objectValue?["params"]?.objectValue?["requestId"]?.stringValue == numberID)
        #expect(numberID != stringID)
    }

    @Test("A request cancelled with notifications/cancelled stops its handler and returns")
    func cancellationStopsHandler() async throws {
        let observed = CancellationObserved()
        let server = Server(info: .init(name: "cancel", version: "1"), capabilities: .init(tools: .init()))
        await server.setHandler(for: CallTool.self) { _, _ in
            await observed.started()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await observed.cancelled()
                throw error
            }
            return .init(content: [])
        }
        let transport = StatelessHTTPServerTransport(
            validators: [])
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let pending = Task {
            await transport.handleRequest(
                post(call(id: 6), version: "2026-07-28", accept: "application/json", authorization: "Bearer a"))
        }
        try await waitUntil { await observed.didStart }
        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":6}}"#
        #expect(await transport.handleRequest(post(cancel, authorization: "Bearer a")).statusCode == 202)

        let response = try #require(await resultInTime(of: pending)).get()
        #expect(response.statusCode == 202)
        try await waitUntil { await observed.didCancel }
    }

    @Test("A slow client's stream keeps the newest messages and the response")
    func boundedBuffering() async throws {
        let transport = try await makeTransport()
        defer { Task { await transport.disconnect() } }
        var incoming = await transport.receive().makeAsyncIterator()

        let pending = Task { await transport.handleRequest(post(call(id: 3), version: "2026-07-28")) }
        let forwarded = try await nextIncoming(&incoming)
        let internalID = try #require(forwarded.objectValue?["id"]?.stringValue)
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"x"}}"#.utf8)
        try await transport.send(notification, options: TransportSendOptions(relatedRequestID: .string(internalID)))
        guard case .stream(let stream) = await pending.value.body else {
            Issue.record("Expected an SSE stream")
            return
        }
        for _ in 0..<3000 {
            try await transport.send(notification, options: TransportSendOptions(relatedRequestID: .string(internalID)))
        }
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":"\#(internalID)","result":{"content":[]}}"#.utf8))

        var chunks: [String] = []
        for try await chunk in stream { chunks.append(String(decoding: chunk, as: UTF8.self)) }
        // Single bounded stage: at most maximumBufferedMessages notifications plus the response.
        #expect(chunks.count <= StatelessHTTPServerTransport.maximumBufferedMessages + 1)
        #expect(chunks.last?.contains(#""result""#) == true)
    }

    @Test("A GET answered by a validator is served; any other GET is 405")
    func getRunsAnsweringValidators() async throws {
        let prm = ProtectedResourceMetadataResponder(
            metadata: OAuthProtectedResourceMetadata(
                resource: "https://mcp.example.com/mcp",
                authorizationServers: ["https://as.example.com"]))
        let transport = try await makeTransport([prm])
        defer { Task { await transport.disconnect() } }

        let document = await transport.handleRequest(
            HTTPRequest(method: "GET", headers: [:], path: "/.well-known/oauth-protected-resource/mcp"))
        #expect(document.statusCode == 200)
        let other = await transport.handleRequest(HTTPRequest(method: "GET", headers: [:], path: "/mcp"))
        #expect(other.statusCode == 405)
    }
}

@Suite("Server configuration coding")
struct ServerConfigurationCodingTests {
    @Test("A configuration encoded before protocol versions still decodes")
    func decodesOldConfiguration() throws {
        let configuration = try JSONDecoder().decode(
            Server.Configuration.self, from: Data(#"{"strict":true}"#.utf8))
        #expect(configuration == Server.Configuration(isStrict: true))
    }

    @Test("A configuration round-trips")
    func roundTrips() throws {
        let configuration = Server.Configuration(
            isStrict: true, protocolVersions: Version.handshake,
            cacheHints: ["tools/list": CacheHint(timeToLive: .seconds(1), scope: .public)],
            defaultCacheHint: CacheHint(timeToLive: .milliseconds(5), scope: .private))
        let data = try JSONEncoder().encode(configuration)
        #expect(try JSONDecoder().decode(Server.Configuration.self, from: data) == configuration)
    }

    @Test("Server.Configuration preserves saved wire keys for isStrict and subscription limits")
    func preservesSavedWireKeys() throws {
        let configuration = Server.Configuration(
            isStrict: true,
            maximumSubscriptionStreams: 8,
            maximumSubscriptionsPerStream: 32
        )
        let wire = try wireString(configuration)
        #expect(wire.contains(#""strict":true"#))
        #expect(wire.contains(#""maximumSubscriptionStreams":8"#))
        #expect(wire.contains(#""maximumSubscriptionsPerStream":32"#))
        let decoded = try JSONDecoder().decode(Server.Configuration.self, from: Data(wire.utf8))
        #expect(decoded == configuration)
        #expect(decoded.isStrict)
        #expect(decoded.maximumSubscriptionStreams == 8)
        #expect(decoded.maximumSubscriptionsPerStream == 32)
    }
}
