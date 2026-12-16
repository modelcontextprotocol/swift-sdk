import MCP

// Snippets for docs/server.md: list-changed notifications.

// snippet: list-changed
/// Tools that change at run time. Each change notifies the clients.
actor ToolCatalog {
    private var tools: [String: Tool] = [:]
    private let server: Server

    init(server: Server) {
        self.server = server
    }

    var all: [Tool] { tools.values.sorted { $0.name < $1.name } }

    func add(_ tool: Tool) async throws {
        tools[tool.name] = tool
        try await server.notify(ToolListChangedNotification.message())
    }

    func remove(_ name: String) async throws {
        guard tools.removeValue(forKey: name) != nil else { return }
        try await server.notify(ToolListChangedNotification.message())
    }
}

func makeDynamicServer() async -> (Server, ToolCatalog) {
    let server = Server(
        name: "dynamic",
        version: "1.0.0",
        // listChanged: true, or listen streams do not carry tool changes.
        capabilities: [.tools(listChanged: true)])
    let catalog = ToolCatalog(server: server)
    await server.setHandler(for: ListTools.self) { _, _ in
        ListTools.Result(await catalog.all)
    }
    return (server, catalog)
}
// endsnippet

// snippet: prompt-and-resource-list-changed
func makeDynamicContentServer() -> Server {
    Server(
        name: "dynamic-content",
        version: "1.0.0",
        capabilities: [
            .prompts(listChanged: true),
            .resources(listChanged: true),
        ])
}

func promptListDidChange(on server: Server) async throws {
    try await server.notify(PromptListChangedNotification.message())
}

func resourceListDidChange(on server: Server) async throws {
    try await server.notify(ResourceListChangedNotification.message())
}
// endsnippet
