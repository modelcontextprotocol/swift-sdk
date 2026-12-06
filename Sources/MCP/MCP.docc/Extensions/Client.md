# ``MCP/Client``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

Model Context Protocol client.

## Overview

`Client` is an actor that connects to an MCP ``Server`` over any ``Transport``—such as ``StdioTransport`` for local subprocesses, ``HTTPClientTransport`` for Streamable HTTP endpoints, or ``InMemoryTransport`` for tests and embedded servers.

By default (`configuration: .default`), ``connect(transport:)`` discovers whether the server supports the stateless `2026-07-28` revision via `server/discover` and falls back to the `initialize` handshake (`2025-11-25` and earlier) automatically. Pass `configuration: .handshake` to keep the handshake, or `configuration: .strict` to validate server capabilities locally before sending requests.

> Important: A connected client must be disconnected: its receive loop and inbound queue keep it, and its transport, alive until ``disconnect()`` is called or the transport closes the connection. Dropping the last reference to a connected client does not end the connection.

### Connect and Call Tools

```swift
import Foundation
import MCP

let transport = HTTPClientTransport(endpoint: URL(string: "http://127.0.0.1:3000/mcp")!)
let client = Client(name: "my-client", version: "1.0.0")

let connection = try await client.connect(transport: transport)
print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

let tools = try await client.listTools().tools
let result = try await client.callTool(name: "echo", arguments: ["text": "Hello, MCP!"])
for text in result.content.compactMap(\.textValue) {
    print(text)
}

await client.disconnect()
```

### Declare Capabilities and Client Handlers

Use array-literal capability and configuration descriptors to advertise client features such as elicitation (`[.elicitation]`), MCP Apps view hosting (`[.ui]`), and tasks (`[.tasks(.whenSupported)]`):

```swift
let client = Client(
    name: "my-host",
    version: "1.0.0",
    capabilities: [.elicitation, .ui],
    configuration: [.tasks(.whenSupported)])

await client.setElicitationHandler { params, _ in
    switch params {
    case .form(let form):
        print("Server asks: \(form.message)")
        return .accept(["confirm": true])
    case .url, .unknown:
        return .decline
    }
}
```

Handlers registered on `Client` serve both protocol eras transparently: `elicitation/create` server requests at `2025-11-25` and `input_required` multi round-trip or task prompts at `2026-07-28`.

### Discover Prompts, Resources, Skills, and Views

Once connected, use `Client`'s typed helpers for every MCP feature:

- **Tools**: ``listTools(cursor:)``, ``callTool(name:arguments:meta:)``, ``submitToolCall(name:arguments:meta:)``, ``startToolCall(name:arguments:meta:)``
- **Prompts**: ``listPrompts(cursor:)``, ``getPrompt(name:arguments:)``
- **Resources & subscriptions**: ``listResources(cursor:)``, ``listResourceTemplates(cursor:)``, ``readResource(uri:)``, ``subscribeToResource(uri:)``, ``listen(for:)``
- **Skills**: ``listSkills(cursor:)``, ``loadSkill(_:options:)``, ``getSkill(uri:)``
- **MCP Apps**: ``readAppResource(uri:listing:)``
- **Long-running tasks**: ``submitToolCall(name:arguments:meta:)``, ``taskHandle(for:)``, ``taskHandle(id:)``
- **Discovery & raw requests**: ``discoverServer(meta:)``, ``perform(_:)``, ``send(_:)``

For complete end-to-end walkthroughs, see <doc:StdioServerAndClient>, <doc:HTTPPromptsAndSkills>, <doc:MCPApps>, <doc:LongRunningTasks>, and <doc:LiveResourcesAndSubscriptions>.
