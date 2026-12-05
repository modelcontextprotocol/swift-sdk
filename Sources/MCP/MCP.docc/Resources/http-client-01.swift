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

let tools = try await client.listTools().tools
print("Tools:", tools.map(\.name).joined(separator: ", "))

let echoResult = try await client.callTool(
    name: "echo",
    arguments: ["text": "Hello over Streamable HTTP!"])
for text in echoResult.content.compactMap(\.textValue) {
    print("Echo:", text)
}
