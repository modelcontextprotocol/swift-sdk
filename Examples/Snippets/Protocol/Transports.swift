import Foundation

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Logging
import MCP

#if canImport(System)
    import System
#endif

// Snippets for docs/protocol.md, section "Transports".

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    /// Serves a server over the process's stdin and stdout until the client goes away, and
    /// throws when reading stdin fails.
    func runStdioServer() async throws {
        // snippet: transport-stdio-server
        let server = Server(name: "example", version: "1.0.0", capabilities: [.tools])
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
        // endsnippet
    }
#endif

#if canImport(System) && os(macOS)
    /// Launches a server executable and connects to it over pipes.
    func connectToSubprocess(executable: URL) async throws -> Client {
        // snippet: transport-stdio-client
        let process = Process()
        process.executableURL = executable
        let toServer = Pipe()
        let fromServer = Pipe()
        process.standardInput = toServer
        process.standardOutput = fromServer
        try process.run()

        let transport = StdioTransport(
            input: FileDescriptor(rawValue: fromServer.fileHandleForReading.fileDescriptor),
            output: FileDescriptor(rawValue: toServer.fileHandleForWriting.fileDescriptor))
        let client = Client(name: "example-client", version: "1.0.0")
        try await client.connect(transport: transport)
        // endsnippet
        return client
    }
#endif

#if HTTPClient
/// Connects to a Streamable HTTP server.
func connectOverHTTP(endpoint: URL) async throws -> Client {
    // snippet: transport-http-client
    let transport = HTTPClientTransport(
        endpoint: endpoint,  // for example http://localhost:3000/mcp
        opensStandaloneStream: true,  // open GET only after a handshake revision is known
        requestModifier: { request in
            request.setValue("example/1.0", forHTTPHeaderField: "User-Agent")
        })
    let client = Client(name: "example-client", version: "1.0.0")
    try await client.connect(transport: transport)
    // endsnippet
    return client
}
#endif

/// Builds a server. Each HTTP session gets its own instance.
@Sendable func makeHTTPServer() async -> Server {
    let server = Server(name: "example", version: "1.0.0", capabilities: [.tools])
    await server.setHandler(for: ListTools.self) { _, _ in [] }
    return server
}

// snippet: transport-stateful-sessions
/// One `Server` and one `StatefulHTTPServerTransport` per `Mcp-Session-Id`.
/// A sketch: it has no session limit and no idle reaper, and starts a server
/// for any request without a session; `Examples/http-server/main.swift` has
/// the guards a deployed router needs.
actor SessionRouter {
    private var sessions: [String: (server: Server, transport: StatefulHTTPServerTransport)] = [:]

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            guard let session = sessions[id] else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            let response = await session.transport.handleRequest(request)
            if request.method == "DELETE", response.statusCode == 200 {
                sessions[id] = nil
                await session.server.stop()
            }
            return response
        }
        // No session yet: the transport accepts only `initialize` here.
        let transport = StatefulHTTPServerTransport()
        let server = await makeHTTPServer()
        do {
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("\(error)"))
        }
        let response = await transport.handleRequest(request)
        // A refused `initialize` (an admission check threw) carries the header
        // too: the transport refuses later requests with its ID, and the entry
        // stays until the session is deleted.
        if let id = response.headers[HTTPHeaderName.sessionID] {
            sessions[id] = (server, transport)
        } else {
            await server.stop()
        }
        return response
    }
}
// endsnippet

// snippet: transport-routing
/// Serves both eras on one endpoint.
actor MCPEndpoint {
    private let stateless = StatelessHTTPServerTransport()
    private let sessions = SessionRouter()
    private var startup: Task<Void, Error>?

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // A 2026-07-28 request names its version in MCP-Protocol-Version.
        guard request.statelessProtocolVersion != nil else {
            return await sessions.handle(request)
        }
        // One shared server answers every stateless request. The first request
        // starts it; the others wait for the same start.
        let startup = self.startup ?? Task { try await makeHTTPServer().start(transport: stateless) }
        self.startup = startup
        do {
            try await startup.value
        } catch {
            if self.startup == startup { self.startup = nil }  // the next request tries again
            return .error(statusCode: 500, .internalError("Server failed to start: \(error)"))
        }
        return await stateless.handleRequest(request)
    }
}
// endsnippet

/// The raw headers and body of a 2026-07-28 `tools/list` request.
func statelessListToolsRequest() throws -> HTTPRequest {
    // snippet: transport-stateless-request
    var meta = Metadata()
    meta.protocolVersion = Version.v2026_07_28
    meta.clientCapabilities = []
    let body = try JSONEncoder().encode(ListTools.request(meta: meta))

    let request = HTTPRequest(
        method: "POST",
        headers: [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            HTTPHeaderName.protocolVersion: Version.v2026_07_28,
            HTTPHeaderName.mcpMethod: ListTools.name,
        ],
        body: body,
        path: "/mcp")
    // endsnippet
    return request
}

/// Inspects the SEP-2243 header parameters declared by a tool's schema.
func toolHeaderParameters() throws -> [Tool.HeaderParameter] {
    // snippet: transport-request-headers
    let tool = Tool(
        name: "deploy", description: "Deploy a service",
        inputSchema: [
            "type": "object",
            "properties": [
                "region": ["type": "string", "x-mcp-header": "Region"],
                "service": ["type": "string"],
            ],
        ])
    let parameters = try tool.headerParameters()  // throws Tool.HeaderParameter.AnnotationError
    for parameter in parameters {
        print("\(parameter.headerName) (\(parameter.type)) <- \(parameter.path.joined(separator: "."))")
    }
    // Mcp-Param-Region (string) <- region
    // endsnippet
    return parameters
}

/// A client and server in one process.
func connectInMemory() async throws -> (Client, Server) {
    // snippet: transport-in-memory
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    let server = Server(name: "example", version: "1.0.0")
    let client = Client(name: "example-client", version: "1.0.0")
    try await server.start(transport: serverTransport)
    try await client.connect(transport: clientTransport)
    // endsnippet
    return (client, server)
}

// snippet: transport-custom
/// A transport over a message channel, for example a WebSocket bridge. The bridge
/// passes each message from the peer to `deliver(_:)`, reads `outgoing`, and calls
/// `disconnect()` when the channel closes.
actor StreamTransport: Transport {
    nonisolated let logger = Logger(label: "example.stream-transport")
    private let outgoing: AsyncStream<Data>.Continuation
    private let incoming: AsyncThrowingStream<Data, Swift.Error>
    private let incomingContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var state = State.idle

    private enum State { case idle, connected, closed }

    init(outgoing: AsyncStream<Data>.Continuation) {
        self.outgoing = outgoing
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream()
    }

    /// Hands a message from the peer to the client or server.
    func deliver(_ data: Data) { incomingContinuation.yield(data) }

    /// A transport serves one connection: it can't connect twice, or after `disconnect()`.
    func connect() async throws {
        switch state {
        case .idle: state = .connected
        case .connected: throw MCPError.alreadyConnected
        case .closed: throw MCPError.connectionClosed
        }
    }

    /// Finishes the stream `receive()` returns; calling it again does nothing more.
    func disconnect() async {
        state = .closed
        outgoing.finish()
        incomingContinuation.finish()
    }

    /// `data` is one JSON-RPC message or batch, without a trailing newline.
    /// `options` carry a related request ID and HTTP headers, which only HTTP
    /// transports use.
    func send(_ data: Data, options: TransportSendOptions) async throws {
        switch state {
        case .idle: throw MCPError.notConnected
        case .connected: outgoing.yield(data)
        case .closed: throw MCPError.connectionClosed
        }
    }

    /// Returns the same stream on every call.
    func receive() -> AsyncThrowingStream<Data, Swift.Error> { incoming }
}
// endsnippet

/// Registers a handler that hands its context to detached work.
func registerDetachedWork(on server: Server) async {
    // snippet: transport-task-local
    await server.setHandler(for: CallTool.self) { _, context in
        // Pass the context into detached work: its properties stay readable.
        let userAgent = await Task.detached {
            context.httpRequest?.value(forHeader: "User-Agent") ?? "unknown"
        }.value
        return .text(userAgent)
    }
    // endsnippet
}

// snippet: transport-stdio-limit
#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
func stdioWithLargeMessages() -> StdioTransport {
    StdioTransport(maximumMessageLength: 64 << 20)
}
#endif
// endsnippet

#if HTTPClient
// snippet: transport-http-limit
func httpWithLargeMessages(endpoint: URL) -> HTTPClientTransport {
    HTTPClientTransport(endpoint: endpoint, maximumMessageLength: 64 << 20) { request in
        request.setValue("example", forHTTPHeaderField: "X-Client")
    }
}
// endsnippet

func directHTTPTransport(
    endpoint: URL,
    requestModifier: (@Sendable (inout URLRequest) async throws -> Void)? = nil
) -> HTTPClientTransport {
    // snippet: transport-http-direct
    let transport = HTTPClientTransport(
        endpoint: endpoint,
        protocolVersion: Version.v2025_11_25,
        requestModifier: requestModifier)
    // A raw initialize response does not call didNegotiate automatically.
    // The explicit revision enables the standalone GET when connect() runs.
    // endsnippet
    return transport
}
#endif
