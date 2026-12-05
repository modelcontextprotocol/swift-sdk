import Foundation
import MCP

let serverName = "com.example/http-example"
let serverVersion = "1.0.0"

func makeServer(skills: InMemorySkillCatalog) async -> Server {
    let server = Server(
        name: serverName,
        version: serverVersion,
        capabilities: [.tools, .prompts, .resources])

    let echo = Tool(
        name: "echo",
        description: "Returns its input",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string", "description": "Text to echo back"]],
            "required": ["text"],
        ])
    await server.setHandler(for: ListTools.self) { _, _ in [echo] }
    await server.setHandler(for: CallTool.self) { params, _ in
        guard params.name == echo.name, let text = params.arguments?["text"]?.stringValue else {
            throw MCPError.invalidParams("echo needs a string argument \"text\"")
        }
        return .text(text)
    }

    return server
}
