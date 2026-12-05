// HTTPClientExample: connects to HTTPServerExample over Streamable HTTP,
// discovers and calls a tool, renders a prompt, and loads a verified skill.
//
// Start the server in one terminal:
//
//   swift run HTTPServerExample --port 3000
//
// Then run this client in another:
//
//   swift run HTTPClientExample http://127.0.0.1:3000/mcp

import Foundation
import MCP

let endpointString =
    CommandLine.arguments.dropFirst().first
    ?? "http://127.0.0.1:3000/mcp"

guard let endpoint = URL(string: endpointString),
    let scheme = endpoint.scheme?.lowercased(),
    scheme == "http" || scheme == "https",
    endpoint.host != nil
else {
    FileHandle.standardError.write(Data("Invalid endpoint URL: \(endpointString)\n".utf8))
    exit(1)
}

let transport = HTTPClientTransport(endpoint: endpoint)
let client = Client(name: "http-client-example", version: "1.0.0")

let connection = try await client.connect(transport: transport)
print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

// 1. Discover and call a tool.
let tools = try await client.listTools().tools
print("Tools:", tools.map(\.name).joined(separator: ", "))

let echoResult = try await client.callTool(
    name: "echo",
    arguments: ["text": "Hello over Streamable HTTP!"])
for text in echoResult.content.compactMap(\.textValue) {
    print("Echo:", text)
}

// 2. Discover and render a prompt.
let prompts = try await client.listPrompts().prompts
print("Prompts:", prompts.map(\.name).joined(separator: ", "))

let promptResult = try await client.getPrompt(
    name: "code_review",
    arguments: ["language": "Swift", "focus": "concurrency"])
if let description = promptResult.description {
    print("Prompt description:", description)
}
for message in promptResult.messages {
    if let text = message.content.textValue {
        print("  [\(message.role.rawValue)] \(text)")
    }
}

// 3. Discover, load, and verify a skill and its reference file.
let skills = try await client.listSkills().skills
print("Skills:", skills.map { $0.name ?? $0.uri }.joined(separator: ", "))

if let entry = skills.first(where: { $0.name == "code-review" }) {
    let loaded = try await client.loadSkill(entry)
    print("Loaded skill:", entry.uri)
    print(loaded.content)

    let checklistData = try await loaded.read(path: "references/checklist.md")
    let checklist = String(decoding: checklistData, as: UTF8.self)
    print("Verified reference (references/checklist.md):")
    print(checklist)
}

await client.disconnect()
exit(echoResult.isError ? 1 : 0)
