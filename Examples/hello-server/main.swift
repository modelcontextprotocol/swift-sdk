// HelloServer: an MCP server with one tool, `greet`, served over stdio.
//
// The server reads JSON-RPC messages from standard input and writes them to
// standard output, one per line. It exits when standard input closes, and
// with status 1 when reading it fails.
// Run it through the HelloClient example, which starts it as a subprocess:
//
//   swift build --product HelloServer
//   swift build --product HelloClient
//   $(swift build --show-bin-path)/HelloClient $(swift build --show-bin-path)/HelloServer

// snippet: hello-server
import Foundation
import MCP

let server = Server(
    info: .init(name: "hello-server", version: "1.0.0"),
    capabilities: .init(tools: .init()))

await server.setHandler(for: ListTools.self) { _, _ in
    ListTools.Result(tools: [
        Tool(
            name: "greet",
            description: "Greets someone by name",
            inputSchema: [
                "type": "object",
                "properties": ["name": ["type": "string", "description": "Who to greet"]],
                "required": ["name"],
            ])
    ])
}

await server.setHandler(for: CallTool.self) { params, _ in
    guard params.name == "greet" else {
        throw MCPError.invalidParams("Unknown tool: \(params.name)")
    }
    let name = params.arguments?["name"]?.stringValue ?? "world"
    return CallTool.Result(content: [.text("Hello, \(name)!")])
}

try await server.start(transport: StdioTransport())
do {
    // Returns when standard input closes; throws when reading it fails.
    try await server.waitUntilFinished()
} catch {
    FileHandle.standardError.write(Data("hello-server: \(error)\n".utf8))
    exit(1)
}
// endsnippet
