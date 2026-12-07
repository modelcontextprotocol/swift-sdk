import Foundation
import MCP

let server = Server(name: "hello-server", version: "1.0.0")

await server.addTool(
    Tool(
        name: "greet",
        description: "Greets someone by name",
        inputSchema: [
            "type": "object",
            "properties": ["name": ["type": "string", "description": "Who to greet"]],
            "required": ["name"],
        ])
) { arguments, _ in
    let name = arguments["name"]?.stringValue ?? "world"
    return .text("Hello, \(name)!")
}

try await server.start(transport: StdioTransport())
do {
    // Returns when standard input closes; throws when reading it fails.
    try await server.waitUntilFinished()
} catch {
    FileHandle.standardError.write(Data("hello-server: \(error)\n".utf8))
    exit(1)
}
