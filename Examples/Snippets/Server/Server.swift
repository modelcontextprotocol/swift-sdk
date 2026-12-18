import MCP

// Snippets for docs/server.md: creating a server and its lifecycle.
// See scripts/weave.swift.

// snippet: create-server
func makeServer() -> Server {
    Server(
        info: Implementation(name: "weather", version: "1.0.0", title: "Weather"),
        instructions: "Use get_weather for current conditions.",
        capabilities: [
            .logging,
            .prompts(listChanged: true),
            .resources(subscribe: true, listChanged: true),
            .tools(listChanged: true),
        ])
}
// endsnippet

// snippet: configuration
/// A server for `initialize` clients only, that rejects requests sent
/// before `initialize`.
func makeHandshakeOnlyServer() -> Server {
    Server(
        name: "legacy",
        version: "1.0.0",
        capabilities: [.tools],
        configuration: [.strict, .handshake])
}
// endsnippet

// snippet: lifecycle-run
/// Serves until the transport closes or, when the calling task is cancelled, until the
/// server is stopped. Throws the transport's error when its receive stream fails.
func serve(_ server: Server, on transport: any Transport) async throws {
    try await server.start(transport: transport)
    try await withTaskCancellationHandler {
        try await server.waitUntilFinished()
    } onCancel: {
        Task { await server.stop() }
    }
}
// endsnippet

// snippet: lifecycle-admission-check
/// Creates a server with an admission check that runs for `initialize` and stateless requests.
func makeAdmittedServer() -> Server {
    Server(
        name: "example",
        version: "1.0.0",
        capabilities: [.tools],
        admissionCheck: { context in
            guard context.clientInfo?.name != "blocked-client" else {
                throw MCPError.invalidRequest("This client is not allowed")
            }
        }
    )
}
// endsnippet

// snippet: request-admission
/// Limits application work while leaving responses, cancellation, and ping responsive.
func makeBoundedServer() -> Server {
    Server(
        name: "bounded", version: "1.0.0",
        configuration: [
            .maximumConcurrentRequests(4),
            .maximumQueuedRequests(8),
        ])
}
// endsnippet
