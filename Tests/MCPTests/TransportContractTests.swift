import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

#if canImport(Network)
    import Network
#endif

#if canImport(XPC)
    import XPC
#endif

// The contract of `Transport`, checked on every SDK transport.

/// An SDK transport the contract tests run on.
enum TransportKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case inMemory
    case stdio
    #if swift(>=6.1)
        case httpClient
    #endif
    case statefulServer
    case statelessServer
    #if canImport(Network)
        case network
    #endif
    #if canImport(XPC)
        case xpc
    #endif

    var testDescription: String { rawValue }
}

/// A transport of one kind, not yet connected.
private struct TransportFixture: Sendable {
    let transport: any Transport
    /// Makes the transport's peer send `message` to it, once it is connected.
    let deliver: @Sendable (_ message: String) async throws -> Void
    /// Releases what the fixture holds besides the transport.
    let tearDown: @Sendable () async -> Void

    static func make(_ kind: TransportKind) async throws -> TransportFixture {
        switch kind {
        case .inMemory:
            let (transport, peer) = InMemoryTransport.makePair()
            return TransportFixture(
                transport: transport,
                deliver: { message in
                    try await peer.connect()
                    try await peer.send(Data(message.utf8))
                },
                tearDown: { await peer.disconnect() })

        case .stdio:
            let (input, writer) = try CloseOnExec.makePipe()
            let (reader, output) = try CloseOnExec.makePipe()
            return TransportFixture(
                transport: StdioTransport(input: input, output: output, logger: nil),
                deliver: { message in
                    let line = Data((message + "\n").utf8)
                    _ = try line.withUnsafeBytes { try writer.writeAll($0) }
                },
                tearDown: {
                    for descriptor in [input, writer, reader, output] { try? descriptor.close() }
                })

        #if swift(>=6.1)
            case .httpClient:
                let key = UUID().uuidString
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [IsolatedMockURLProtocol.self]
                configuration.httpAdditionalHeaders = [IsolatedMockURLProtocol.sessionKeyHeader: key]
                let endpoint = URL(string: "http://127.0.0.1:9/mcp")!
                let transport = HTTPClientTransport(endpoint: endpoint, configuration: configuration, opensStandaloneStream: false)
                return TransportFixture(
                    transport: transport,
                    deliver: { message in
                        // The server's answer to a request is what the transport yields.
                        await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                            (
                                HTTPURLResponse(
                                    url: endpoint, statusCode: 200, httpVersion: "HTTP/1.1",
                                    headerFields: ["Content-Type": "application/json"])!,
                                Data(message.utf8)
                            )
                        }
                        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"c1","method":"ping"}"#.utf8))
                    },
                    tearDown: {})
        #endif

        case .statefulServer:
            let transport = StatefulHTTPServerTransport()
            return TransportFixture(
                transport: transport,
                deliver: { message in
                    // The POST waits for the response; the message reaches receive() first.
                    Task {
                        _ = await transport.handleRequest(
                            HTTPRequest(
                                method: "POST",
                                headers: [
                                    "Content-Type": "application/json",
                                    "Accept": "application/json, text/event-stream",
                                ],
                                body: Data(message.utf8)))
                    }
                },
                tearDown: {})

        case .statelessServer:
            let transport = StatelessHTTPServerTransport()
            return TransportFixture(
                transport: transport,
                deliver: { message in
                    Task {
                        _ = await transport.handleRequest(
                            HTTPRequest(
                                method: "POST",
                                headers: ["Content-Type": "application/json", "Accept": "application/json"],
                                body: Data(message.utf8)))
                    }
                },
                tearDown: {})

        #if canImport(Network)
            case .network:
                let connection = MockNetworkConnection()
                return TransportFixture(
                    transport: NetworkTransport(connection),
                    deliver: { message in connection.queueDataForReceiving(Data((message + "\n").utf8)) },
                    tearDown: {})
        #endif

        #if canImport(XPC)
            case .xpc:
                let connection = MockXPCConnection()
                return TransportFixture(
                    transport: XPCTransport(liveConnection: connection),
                    deliver: { message in
                        connection.deliver(XPCTransport.WireFormat.encode(Data(message.utf8)))
                    },
                    tearDown: {})
        #endif
        }
    }
}

/// A message every transport kind yields as one element: an `initialize`
/// request for the server transports, the response to the HTTP client's
/// request, and a plain message for the others. Each contains `"c1"`, except
/// in the stateless transport, which replaces request IDs with its own.
private func probe(for kind: TransportKind) -> String {
    switch kind {
    case .statefulServer, .statelessServer:
        #"{"jsonrpc":"2.0","id":"c1","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
    default:
        #"{"jsonrpc":"2.0","id":"c1","result":{}}"#
    }
}

/// Whether `stream` finishes, normally or with an error, within `limit`.
private func finishes(
    _ stream: AsyncThrowingStream<Data, Swift.Error>, within limit: Duration = .seconds(10)
) async -> Bool {
    let result = await outcome(within: limit) {
        for try await _ in stream {}
    }
    return !result.didTimeOut
}

/// The first element of `stream`, waiting at most `limit`.
private func firstElement(
    of stream: AsyncThrowingStream<Data, Swift.Error>, within limit: Duration = .seconds(10)
) async -> Data? {
    let result = await outcome(within: limit) { () -> Data? in
        var iterator = stream.makeAsyncIterator()
        return try await iterator.next()
    }
    guard case .returned(let data) = result else { return nil }
    return data
}

private let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)

@Suite("Transport contract", .timeLimit(.minutes(2)))
struct TransportContractTests {
    @Test("connect() on a connected transport throws alreadyConnected", arguments: TransportKind.allCases)
    func connectTwiceThrows(kind: TransportKind) async throws {
        let fixture = try await TransportFixture.make(kind)
        try await fixture.transport.connect()
        await #expect(throws: MCPError.alreadyConnected) { try await fixture.transport.connect() }
        await fixture.transport.disconnect()
        await fixture.tearDown()
    }

    @Test("connect() after disconnect() throws connectionClosed", arguments: TransportKind.allCases)
    func connectAfterDisconnectThrows(kind: TransportKind) async throws {
        let connected = try await TransportFixture.make(kind)
        try await connected.transport.connect()
        await connected.transport.disconnect()
        await #expect(throws: MCPError.connectionClosed) { try await connected.transport.connect() }
        await connected.tearDown()

        // Also when it never connected.
        let unused = try await TransportFixture.make(kind)
        await unused.transport.disconnect()
        await #expect(throws: MCPError.connectionClosed) { try await unused.transport.connect() }
        await unused.tearDown()
    }

    @Test("send before connect() throws notConnected", arguments: TransportKind.allCases)
    func sendBeforeConnectThrows(kind: TransportKind) async throws {
        let fixture = try await TransportFixture.make(kind)
        await #expect(throws: MCPError.notConnected) {
            try await fixture.transport.send(notification, options: TransportSendOptions())
        }
        await #expect(throws: MCPError.notConnected) { try await fixture.transport.send(notification) }
        await fixture.transport.disconnect()
        await fixture.tearDown()
    }

    @Test("disconnect() twice, or before connect(), returns and finishes the stream", arguments: TransportKind.allCases)
    func disconnectIsIdempotent(kind: TransportKind) async throws {
        let unused = try await TransportFixture.make(kind)
        await unused.transport.disconnect()
        await unused.transport.disconnect()
        #expect(await finishes(await unused.transport.receive()))
        await unused.tearDown()

        let connected = try await TransportFixture.make(kind)
        try await connected.transport.connect()
        await connected.transport.disconnect()
        await connected.transport.disconnect()
        #expect(await finishes(await connected.transport.receive()))
        await connected.tearDown()
    }

    @Test("send after disconnect() throws connectionClosed", arguments: TransportKind.allCases)
    func sendAfterDisconnectThrows(kind: TransportKind) async throws {
        let fixture = try await TransportFixture.make(kind)
        try await fixture.transport.connect()
        await fixture.transport.disconnect()
        await #expect(throws: MCPError.connectionClosed) {
            try await fixture.transport.send(notification, options: TransportSendOptions())
        }
        await #expect(throws: MCPError.connectionClosed) { try await fixture.transport.send(notification) }
        await fixture.tearDown()
    }

    @Test("receive() returns the same stream on every call", arguments: TransportKind.allCases)
    func receiveReturnsOneStream(kind: TransportKind) async throws {
        let fixture = try await TransportFixture.make(kind)
        let first = await fixture.transport.receive()
        _ = await fixture.transport.receive()
        try await fixture.transport.connect()
        _ = await fixture.transport.receive()

        // A message reaches the stream of the first call: there is only one.
        try await fixture.deliver(probe(for: kind))
        let data = try #require(await firstElement(of: first))
        let received = String(decoding: data, as: UTF8.self)
        #expect(received.contains(kind == .statelessServer ? #""initialize""# : #""c1""#))

        await fixture.transport.disconnect()
        await fixture.tearDown()
    }

    @Test("disconnect() finishes the stream for every caller of receive()", arguments: TransportKind.allCases)
    func disconnectFinishesEveryStream(kind: TransportKind) async throws {
        let fixture = try await TransportFixture.make(kind)
        try await fixture.transport.connect()
        let first = await fixture.transport.receive()
        let second = await fixture.transport.receive()
        await fixture.transport.disconnect()
        #expect(await finishes(first))
        #expect(await finishes(second))
        await fixture.tearDown()
    }
}
