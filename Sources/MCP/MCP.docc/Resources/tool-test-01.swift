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

// InMemoryTransport links both sides in the same process—ideal for trying out
// tools and writing fast tests without sockets or subprocesses. In the next
// tutorial, you will swap this for StdioTransport.
let (clientTransport, serverTransport) = InMemoryTransport.makePair()
try await server.start(transport: serverTransport)

let client = Client(name: "hello-client", version: "1.0.0")
_ = try await client.connect(transport: clientTransport)

let tools = try await client.listTools().tools
print("Tools:", tools.map(\.name).joined(separator: ", "))

let result = try await client.callTool(name: "greet", arguments: ["name": "Swift"])
for line in result.content.compactMap(\.textValue) {
    print(line)
}

await client.disconnect()
await server.stop()
