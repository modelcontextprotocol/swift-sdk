# ``MCP/Server``

## Overview

`Server` is an actor that exposes MCP tools, prompts, resources, skills, tasks, and HTML app views over any ``Transport``. One `Server` serves both protocol eras simultaneously—handling stateless `2026-07-28` requests (`server/discover` and `_meta` envelopes) alongside `2025-11-25` `initialize` sessions.

Register handlers with ``setHandler(for:_:)``—capabilities are derived automatically when `capabilities:` is omitted, or pass explicit array-literal descriptors when you need flags such as `listChanged`, `subscribe`, or `.logging`—and start the server on a transport.

### Create and Run a Stdio Server

```swift
import Foundation
import MCP

let server = Server(name: "hello-server", version: "1.0.0")

await server.setHandler(for: ListTools.self) { _, _ in
    [
        Tool(
            name: "greet",
            description: "Greets someone by name",
            inputSchema: [
                "type": "object",
                "properties": ["name": ["type": "string"]],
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
try await server.waitUntilFinished()
```

Pass `info: Implementation(name:version:title:description:websiteURL:icons:)` instead of `name:version:` when you want to advertise display metadata or icons.

### Combine Capabilities and Install Extensions

Combine multiple capabilities in one array literal and install built-in protocol extensions before calling ``start(transport:)``:

```swift
let server = Server(
    name: "workspace-server",
    version: "1.0.0",
    capabilities: [
        .tools(listChanged: true),
        .prompts,
        .resources(subscribe: true, listChanged: true),
    ],
    admissionCheck: { context in
        guard context.clientInfo?.name != "blocked-client" else {
            throw MCPError.invalidRequest("Client not permitted")
        }
    })

await server.serveTasks(with: TaskManager())
await server.serveSkills(from: InMemorySkillCatalog(packages))
await server.serveAppResources([dashboardView])
```

- ``serveTasks(with:)`` and ``serveSkills(from:listsInResources:)`` must be called **before** ``start(transport:)``.
- ``serveAppResources(_:listsInResources:)`` can be called before or after ``start(transport:)`` to publish or update `ui://` views.
- ``Server/AdmissionCheck`` runs for both handshake `initialize` requests and stateless `2026-07-28` requests.

### Serve Over Streamable HTTP

The HTTP server transports are framework-neutral: convert your framework's request to ``HTTPRequest``, pass it to ``StatelessHTTPServerTransport/handleRequest(_:)`` (one shared `Server` for `2026-07-28`) or a per-session ``StatefulHTTPServerTransport`` (for `initialize` clients), and write the returned ``HTTPResponse``.

For complete end-to-end walkthroughs, see <doc:StdioServerAndClient>, <doc:HTTPPromptsAndSkills>, <doc:MCPApps>, <doc:LongRunningTasks>, and <doc:LiveResourcesAndSubscriptions>.
