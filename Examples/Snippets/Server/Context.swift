import MCP

// Snippets for docs/server.md: handler context, capabilities, pagination.

// snippet: handler-context
func describeCaller(_ context: Server.HandlerContext) -> String {
    let era = context.isStateless ? "stateless" : "handshake"
    return [
        "protocol: \(context.protocolVersion ?? "none") (\(era))",
        "client: \(context.clientInfo?.name ?? "anonymous")",
        "elicitation: \(context.clientCapabilities?.elicitation != nil)",
        "log level: \(context.logLevel?.rawValue ?? "none")",
        "server requests: \(context.profile?.allowsServerRequests ?? true)",
    ].joined(separator: "\n")
}
// endsnippet

// snippet: http-context
/// The bearer token of the HTTP request being handled, if any.
func bearerToken(from context: Server.HandlerContext) -> String? {
    guard let header = context.httpRequest?.value(forHeader: HTTPHeaderName.authorization),
        header.hasPrefix("Bearer ")
    else { return nil }
    return String(header.dropFirst("Bearer ".count))
}

/// Pass the context into detached work; its data properties stay readable after the handler returns.
func audit(_ tool: String, context: Server.HandlerContext, record: @escaping @Sendable (String, String?) async -> Void) {
    Task.detached {
        await record(tool, context.clientInfo?.name)
    }
}
// endsnippet

// snippet: capabilities
let auditExtension = "com.example/audit"

func makeServerWithExtension() -> Server {
    Server(
        name: "audited",
        version: "1.0.0",
        capabilities: [
            .completions,
            .tools(listChanged: true),
            .experimental("com.example/beta", value: true),
            .extension(auditExtension, settings: ["retentionDays": 30]),
        ])
}

/// Whether the client declared the audit extension, for this request.
func clientSupportsAudit(_ context: Server.HandlerContext) -> Bool {
    context.clientCapabilities?.extensions?[auditExtension] != nil
}
// endsnippet

// snippet: pagination
func registerPagedTools(on server: Server, tools: [Tool], pageSize: Int = 50) async {
    await server.setHandler(for: ListTools.self) { params, _ in
        // The cursor is opaque to clients. Here it is the index of the next tool.
        let start = params.cursor.map { Int($0) ?? -1 } ?? 0
        guard (0...tools.count).contains(start) else {
            throw MCPError.invalidParams("Invalid cursor")
        }
        let end = min(start + pageSize, tools.count)
        return ListTools.Result(
            tools: Array(tools[start..<end]),
            nextCursor: end < tools.count ? String(end) : nil)
    }
}
// endsnippet
