import Foundation
import MCP

// Snippets for docs/quick_start.md. See scripts/weave.swift.

/// The HelloServer example's server, without a transport.
func makeGreetServer() async -> Server {
    let server = Server(name: "hello-server", version: "1.0.0", capabilities: [.tools])
    await server.setHandler(for: ListTools.self) { _, _ in
        [
            Tool(
                name: "greet", description: "Greets someone by name",
                inputSchema: ["type": "object", "properties": ["name": ["type": "string"]]])
        ]
    }
    await server.setHandler(for: CallTool.self) { params, _ in
        let name = params.arguments?["name"]?.stringValue ?? "world"
        return .text("Hello, \(name)!")
    }
    return server
}

// snippet: in-process
/// Connects a client to a server in the same process and calls `greet`.
func greetInProcess() async throws -> String {
    let server = await makeGreetServer()
    // InMemoryTransport links both sides in one process for quick demos and tests.
    // A real app swaps in StdioTransport or an HTTP transport instead.
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)

    let client = Client(name: "hello-client", version: "1.0.0")
    try await client.connect(transport: clientTransport)
    let content = try await client.callTool(name: "greet", arguments: ["name": "Swift"]).content

    await client.disconnect()
    await server.stop()
    return content.first?.textValue ?? ""
}
// endsnippet

// snippet: http-server
/// Starts the greet server behind a stateless HTTP transport.
func startHTTPGreetServer() async throws -> StatelessHTTPServerTransport {
    let server = await makeGreetServer()
    let transport = StatelessHTTPServerTransport()
    try await server.start(transport: transport)
    return transport
}

/// Your HTTP framework calls this for each request to the MCP endpoint.
func respond(to request: HTTPRequest, using transport: some HTTPServerTransport) async
    -> HTTPResponse
{
    let response = await transport.handleRequest(request)
    // Write response.statusCode and response.headers, then switch on
    // response.body (.empty, .data, or .stream).
    return response
}
// endsnippet

#if HTTPClient
// snippet: http-client
/// Connects to an MCP server over Streamable HTTP.
func connectOverHTTP(to endpoint: URL) async throws -> Client {
    let transport = HTTPClientTransport(endpoint: endpoint)
    let client = Client(name: "hello-client", version: "1.0.0")
    try await client.connect(transport: transport)
    return client
}
// endsnippet
#endif
