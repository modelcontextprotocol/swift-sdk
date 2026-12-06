import Foundation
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
            ])
    ]
}

await server.setHandler(for: CallTool.self) { params, _ in
    guard params.name == "greet" else {
        throw MCPError.invalidParams("Unknown tool: \(params.name)")
    }
    let name = params.arguments?["name"]?.stringValue ?? "world"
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
