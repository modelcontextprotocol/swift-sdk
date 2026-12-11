import MCP

struct GreetArguments: Decodable, Sendable {
    var name: String?
}

let server = Server(name: "hello-server", version: "1.0.0")

await server.addTool(
    Tool(
        name: "greet",
        description: "Greets someone by name",
        inputSchema: [
            "type": "object",
            "properties": ["name": ["type": "string", "description": "Who to greet"]],
            "required": ["name"],
        ],
        annotations: [.readOnly, .idempotent]),
    arguments: GreetArguments.self
) { arguments, _ in
    let name = arguments.name ?? "world"
    return .text("Hello, \(name)!")
}
