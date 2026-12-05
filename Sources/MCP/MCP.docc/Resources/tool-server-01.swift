import MCP

let server = Server(name: "hello-server", version: "1.0.0", capabilities: [.tools])

await server.setHandler(for: ListTools.self) { _, _ in
    [
        Tool(
            name: "greet",
            description: "Greets someone by name",
            inputSchema: [
                "type": "object",
                "properties": ["name": ["type": "string", "description": "Who to greet"]],
                "required": ["name"],
            ],
            annotations: [.readOnly, .idempotent])
    ]
}
