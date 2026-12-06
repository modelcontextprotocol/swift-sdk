import Foundation
import MCP

let serverName = "com.example/http-example"
let serverVersion = "1.0.0"

func makeServer(skills: InMemorySkillCatalog) async -> Server {
    let server = Server(name: serverName, version: serverVersion)

    let echo = Tool(
        name: "echo",
        description: "Returns its input",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string", "description": "Text to echo back"]],
            "required": ["text"],
        ])
    await server.addTool(echo) { arguments, _ in
        guard let text = arguments["text"]?.stringValue else {
            throw MCPError.invalidParams("echo needs a string argument \"text\"")
        }
        return .text(text)
    }

    return server
}
