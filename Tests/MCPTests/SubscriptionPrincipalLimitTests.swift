import Foundation
import Testing

@testable import MCP

/// The principal the resolver returns; the tests switch it between streams.
private actor CurrentPrincipal {
    private(set) var value: String?
    init(_ value: String?) { self.value = value }
    func set(_ value: String?) { self.value = value }
}

private actor ListenCallCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

@Suite("subscriptions/listen limits per principal", .timeLimit(.minutes(2)))
struct SubscriptionPrincipalLimitTests {
    private func listenRequest(_ id: Int) -> Data {
        Data(
            #"{"jsonrpc":"2.0","id":\#(id),"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
                .utf8)
    }

    private func makeServer(streams: Int, perPrincipal: Int) -> Server {
        Server(
            info: .init(name: "listen", version: "1.0"),
            capabilities: .init(tools: .init(listChanged: true)),
            configuration: .init(
                maximumSubscriptionStreams: streams, maximumSubscriptionStreamsPerPrincipal: perPrincipal))
    }

    private func connect(_ server: Server) async throws -> Client {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "probe", version: "1.0"))
        try await client.connect(transport: clientTransport)
        return client
    }

    private func expectRefused(
        _ client: Client, message: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await #expect(sourceLocation: sourceLocation) {
            _ = try await client.listen(for: .init(toolsListChanged: true))
        } throws: { error in
            (error as? MCPError)?.code == -32600
                && (error as? MCPError)?.data?.objectValue?["detail"] == .string(message)
        }
    }

    @Test("Without a principal, one caller can hold every stream the server allows")
    func serverWideLimitOnly() async throws {
        let server = makeServer(streams: 2, perPrincipal: 1)
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        // The per-principal limit does not apply without a resolver.
        _ = try await client.listen(for: .init(toolsListChanged: true))
        _ = try await client.listen(for: .init(toolsListChanged: true))
        await expectRefused(client, message: "Too many open subscriptions/listen streams")
    }

    @Test("A principal at its limit is refused while other principals still get streams")
    func perPrincipalLimit() async throws {
        let server = makeServer(streams: 10, perPrincipal: 1)
        let current = CurrentPrincipal("alice")
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in await current.value })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        await expectRefused(client, message: "Too many open subscriptions/listen streams for this caller")

        await current.set("bob")
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 2)
    }

    @Test("Principals are compared byte for byte")
    func byteExactPrincipals() async throws {
        let server = makeServer(streams: 10, perPrincipal: 1)
        let current = CurrentPrincipal("user-K")
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in await current.value })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        // U+212A KELVIN SIGN is canonically equivalent to "K" but another principal.
        await current.set("user-\u{212A}")
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 2)
    }

    @Test("Callers without a principal share one allowance")
    func nilPrincipalsShare() async throws {
        let server = makeServer(streams: 10, perPrincipal: 1)
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in nil })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        await expectRefused(client, message: "Too many open subscriptions/listen streams for this caller")
    }

    @Test("A full shared allowance of callers without a principal does not refuse a principal")
    func nilAllowanceDoesNotBlockPrincipals() async throws {
        let server = makeServer(streams: 10, perPrincipal: 1)
        let current = CurrentPrincipal(nil)
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in await current.value })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        await current.set("alice")
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 2)
    }

    @Test("A closed stream frees its principal's allowance")
    func closedStreamFreesAllowance() async throws {
        let server = makeServer(streams: 10, perPrincipal: 1)
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in "alice" })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.listen(for: .init(toolsListChanged: true))
        await first.cancel()
        #expect(await eventually { await server.openSubscriptionCount == 0 })
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 1)
    }

    @Test("The server-wide limit still applies across principals")
    func serverWideLimitStillApplies() async throws {
        let server = makeServer(streams: 1, perPrincipal: 5)
        let current = CurrentPrincipal("alice")
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in await current.value })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        await current.set("bob")
        await expectRefused(client, message: "Too many open subscriptions/listen streams")
    }

    @Test("Untracked streams do not consume the anonymous allowance")
    func untrackedStreamIsSeparate() async throws {
        let server = makeServer(streams: 3, perPrincipal: 1)
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in nil })
        _ = try await client.listen(for: .init(toolsListChanged: true))
        await expectRefused(client, message: "Too many open subscriptions/listen streams for this caller")
        await server.setSubscriptionPrincipal(nil)
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await server.openSubscriptionCount == 3)
    }

    @Test("Non-positive principal limits clamp to one and allow one stream")
    func nonPositiveLimit() async throws {
        for limit in [0, -1] {
            let server = makeServer(streams: 3, perPrincipal: limit)
            let calls = ListenCallCount()
            await server.setSubscriptionPrincipal(PrincipalResolver { _ in
                await calls.increment()
                return "alice"
            })
            let client = try await connect(server)
            #expect(await server.configuration.maximumSubscriptionStreamsPerPrincipal == 1)
            _ = try await client.listen(for: .init(toolsListChanged: true))
            await expectRefused(client, message: "Too many open subscriptions/listen streams for this caller")
            #expect(await calls.value == 2)
            await client.disconnect()
            await server.stop()
        }
    }

    @Test("Invalid filters and missing capabilities take precedence over stream limits")
    func validationPrecedesCapacity() async throws {
        let server = makeServer(streams: 1, perPrincipal: 1)
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }
        _ = try await client.listen(for: .init(toolsListChanged: true))
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in
            await gate.wait()
            return "alice"
        })
        await #expect {
            _ = try await client.listen(for: .init(resourceSubscriptions: [String(repeating: "x", count: 4097)]))
        } throws: { error in
            (error as? MCPError)?.code == -32602
        }
        await #expect {
            _ = try await client.listen(for: .init(taskIDs: ["task-1"]))
        } throws: { error in
            (error as? MCPError)?.code == -32021
        }
        #expect(await gate.arrivals == 0)
    }

    @Test("Concurrent listens cannot exceed the principal allowance")
    func concurrentResolution() async throws {
        let server = makeServer(streams: 3, perPrincipal: 1)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in
            await gate.wait()
            return "alice"
        })
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }
        await transport.queue(data: listenRequest(1))
        await transport.queue(data: listenRequest(2))
        #expect(await eventually { await gate.arrivals == 2 })
        await gate.open()
        #expect(await eventually { await transport.sentMessages.count >= 2 })
        let sent = await transport.sentMessages
        #expect(sent.filter { $0.contains(SubscriptionsAcknowledgedNotification.name) }.count == 1)
        #expect(sent.filter { $0.contains("Too many open subscriptions/listen streams for this caller") }.count == 1)
        #expect(await server.openSubscriptionCount == 1)
    }

    @Test("Stopping while the resolver waits does not acknowledge the stream")
    func stopDuringResolution() async throws {
        let server = makeServer(streams: 3, perPrincipal: 1)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        let authorized = ListenCallCount()
        await server.setSubscriptionAuthorizer { filter, _ in
            await authorized.increment()
            return filter
        }
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in
            await gate.wait()
            return "alice"
        })
        let transport = MockTransport()
        try await server.start(transport: transport)
        await transport.queue(data: listenRequest(1))
        #expect(await eventually { await gate.arrivals == 1 })
        await server.stop()
        await gate.open()
        #expect(await eventually { await server.listenRequestCount == 0 })
        #expect(!(await transport.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) }))
        #expect(await server.openSubscriptionCount == 0)
        #expect(await authorized.value == 0)
    }

    @Test("Cancelling while the resolver waits does not authorize or acknowledge")
    func cancelDuringResolution() async throws {
        let server = makeServer(streams: 3, perPrincipal: 1)
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        let authorized = ListenCallCount()
        await server.setSubscriptionAuthorizer { filter, _ in
            await authorized.increment()
            return filter
        }
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in
            await gate.wait()
            return "alice"
        })
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }
        await transport.queue(data: listenRequest(1))
        #expect(await eventually { await gate.arrivals == 1 })
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#.utf8))
        await transport.queue(data: Data(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#.utf8))
        #expect(await eventually { await transport.sentMessages.contains { $0.contains("\"id\":9") } })
        await gate.open()
        #expect(await eventually { await server.listenRequestCount == 0 })
        #expect(!(await transport.sentMessages.contains { $0.contains(SubscriptionsAcknowledgedNotification.name) }))
        #expect(await authorized.value == 0)
    }

    @Test("The resolver receives the HTTP request context")
    func httpRequestContext() async throws {
        let server = makeServer(streams: 3, perPrincipal: 1)
        let captured = CurrentPrincipal(nil)
        await server.setSubscriptionPrincipal(PrincipalResolver { context in
            let token = context.httpRequest?.value(forHeader: "Authorization")
            await captured.set(token)
            return token
        })
        let transport = StatelessHTTPServerTransport(keepAliveInterval: nil)
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                    "Authorization": "Bearer alice",
                    HTTPHeaderName.protocolVersion: "2026-07-28", MCPRequestHeaders.method: "subscriptions/listen",
                ],
                body: listenRequest(1)))
        guard case .stream(let events) = response.body else {
            Issue.record("expected an SSE stream, got \(response.statusCode)")
            return
        }
        #expect(await eventually { await captured.value == "Bearer alice" })
        #expect(await eventually { await server.openSubscriptionCount == 1 })
        await server.closeSubscriptions()
        for try await _ in events {}
        #expect(await server.openSubscriptionCount == 0)
    }

    @Test("Configuration codes the per-principal limit and defaults it when absent")
    func configurationCoding() throws {
        let configuration = Server.Configuration(maximumSubscriptionStreamsPerPrincipal: 7)
        let data = try JSONEncoder().encode(configuration)
        #expect(String(decoding: data, as: UTF8.self).contains(#""maximumSubscriptionStreamsPerPrincipal":7"#))
        #expect(try JSONDecoder().decode(Server.Configuration.self, from: data) == configuration)

        let saved = try JSONDecoder().decode(Server.Configuration.self, from: Data(#"{"strict":false}"#.utf8))
        #expect(saved.maximumSubscriptionStreamsPerPrincipal == 100)

        let options: Server.Configuration = [.maximumSubscriptionStreamsPerPrincipal(3)]
        #expect(options.maximumSubscriptionStreamsPerPrincipal == 3)
    }

    @Test("In-flight listen requests reserve principal capacity before authorization and release it on failure")
    func inFlightReservationBlocksBurstAndReleasesOnFailure() async throws {
        let server = makeServer(streams: 3, perPrincipal: 1)
        let current = CurrentPrincipal("alice")
        let gate = ValidationGate()
        defer { Task { await gate.open() } }
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in await current.value })
        await server.setSubscriptionAuthorizer { filter, _ in
            await gate.wait()
            return filter
        }
        let transport = MockTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        // Request 1 reserves alice's slot and suspends inside the authorizer.
        await transport.queue(data: listenRequest(1))
        #expect(await eventually { await gate.arrivals == 1 })

        // Request 2 for alice is refused immediately without entering the authorizer.
        await transport.queue(data: listenRequest(2))
        #expect(
            await eventually {
                await transport.sentMessages.contains {
                    $0.contains("\"id\":2") && $0.contains("Too many open subscriptions/listen streams for this caller")
                }
            })
        #expect(await gate.arrivals == 1)

        // Another principal still enters the authorizer independently.
        await current.set("bob")
        await transport.queue(data: listenRequest(3))
        #expect(await eventually { await gate.arrivals == 2 })

        await gate.open()
        #expect(await eventually { await server.openSubscriptionCount == 2 })

        // Verify a failing authorizer releases the reserved slot for the same principal.
        let failingServer = makeServer(streams: 3, perPrincipal: 1)
        let attempts = ListenCallCount()
        await failingServer.setSubscriptionPrincipal(PrincipalResolver { _ in "alice" })
        await failingServer.setSubscriptionAuthorizer { filter, _ in
            await attempts.increment()
            if await attempts.value == 1 {
                throw MCPError.invalidRequest("Denied")
            }
            return filter
        }
        let client = try await connect(failingServer)
        defer { Task { await client.disconnect(); await failingServer.stop() } }
        await #expect(throws: MCPError.self) {
            _ = try await client.listen(for: .init(toolsListChanged: true))
        }
        _ = try await client.listen(for: .init(toolsListChanged: true))
        #expect(await failingServer.openSubscriptionCount == 1)
    }
}
