import Foundation
import Testing

@testable import MCP

/// The principal the resolver returns; the tests switch it between streams.
private actor CurrentPrincipal {
    private(set) var value: String?
    init(_ value: String?) { self.value = value }
    func set(_ value: String?) { self.value = value }
}

@Suite("subscriptions/listen limits per principal")
struct SubscriptionPrincipalLimitTests {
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
        _ client: Client, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await #expect(sourceLocation: sourceLocation) {
            _ = try await client.listen(for: .init(toolsListChanged: true))
        } throws: { error in
            (error as? MCPError)?.code == -32600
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
        await expectRefused(client)
    }

    @Test("A principal at its limit is refused while other principals still get streams")
    func perPrincipalLimit() async throws {
        let server = makeServer(streams: 10, perPrincipal: 1)
        let current = CurrentPrincipal("alice")
        await server.setSubscriptionPrincipal(PrincipalResolver { _ in await current.value })
        let client = try await connect(server)
        defer { Task { await client.disconnect(); await server.stop() } }

        _ = try await client.listen(for: .init(toolsListChanged: true))
        await expectRefused(client)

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
        await expectRefused(client)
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
        await expectRefused(client)
    }

    @Test("Configuration codes the per-principal limit and defaults it when absent")
    func configurationCoding() throws {
        let configuration = Server.Configuration(maximumSubscriptionStreamsPerPrincipal: 7)
        let data = try JSONEncoder().encode(configuration)
        #expect(String(decoding: data, as: UTF8.self).contains(#""maxSubscriptionStreamsPerPrincipal":7"#))
        #expect(try JSONDecoder().decode(Server.Configuration.self, from: data) == configuration)

        let saved = try JSONDecoder().decode(Server.Configuration.self, from: Data(#"{"strict":false}"#.utf8))
        #expect(saved.maximumSubscriptionStreamsPerPrincipal == 100)

        let options: Server.Configuration = [.maximumSubscriptionStreamsPerPrincipal(3)]
        #expect(options.maximumSubscriptionStreamsPerPrincipal == 3)
    }
}
