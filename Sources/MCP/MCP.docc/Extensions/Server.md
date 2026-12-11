# ``MCP/Server``

## Overview

`Server` is an actor that exposes MCP tools, prompts, resources, skills, tasks, and HTML app views over any ``Transport``. One `Server` serves both protocol eras simultaneously—handling stateless `2026-07-28` requests (`server/discover` and `_meta` envelopes) alongside `2025-11-25` `initialize` sessions.

Register individual tools, prompts, resources, URI templates, and argument completions with ``addTool(_:handler:)``, ``addPrompt(_:handler:)``, ``addResource(_:handler:)``, ``addResourceTemplate(_:handler:)``, and ``addCompletion(for:argument:handler:)``—which automatically enable capabilities (and emit list-changed notifications for tools, prompts, and resources)—or install low-level method handlers directly with ``setHandler(for:_:)``, then start the server on a transport.

### Create and Run a Stdio Server

```swift
import Foundation
import MCP

let server = Server(name: "hello-server", version: "1.0.0")

await server.addTool(
    Tool(
        name: "greet",
        description: "Greets someone by name",
        inputSchema: [
            "type": "object",
            "properties": ["name": ["type": "string"]],
            "required": ["name"],
        ])
) { arguments, _ in
    let name = arguments["name"]?.stringValue ?? "world"
    return .text("Hello, \(name)!")
}

try await server.start(transport: StdioTransport())
try await server.waitUntilFinished()
```

Pass `info: Implementation(name:version:title:description:websiteURL:icons:)` instead of `name:version:` when you want to advertise display metadata or icons. When you need custom pagination, dynamic catalogs, or custom method dispatch, install low-level handlers directly with ``setHandler(for:_:)``.

### Combine Capabilities and Install Extensions

When you omit `capabilities:`, `Server` derives capabilities automatically from registered tools, prompts, resources, completions, handlers, and extensions. Pass explicit `capabilities:` (such as `[.tools(listChanged: true), .prompts, .resources(subscribe: true, listChanged: true)]`, or `[]` to disable derivation) to override automatic derivation.

Install built-in protocol extensions before calling ``start(transport:)``:

```swift
let server = Server(
    name: "workspace-server",
    version: "1.0.0",
    admissionCheck: { context in
        guard context.clientInfo?.name != "blocked-client" else {
            throw MCPError.invalidRequest("Client not permitted")
        }
    })

await server.serveTasks(with: TaskManager())
await server.serveSkills(packages)
await server.serveAppResources([dashboardView])
```

- ``serveTasks(with:)``, ``serveSkills(_:listsInResources:)``, ``serveSkills(from:listsInResources:)``, and ``serveAppResources(_:listsInResources:)`` must all be called **before** ``start(transport:)``.
- All three `serve*` APIs always advertise their extension, even when you pass explicit
  `capabilities:` to the initializer.
- ``Server/AdmissionCheck`` runs for both handshake `initialize` requests and stateless `2026-07-28` requests.
- ``Server/configuration`` is `nonisolated let`, and ``Configuration/maximumSubscriptionsPerStream`` caps resource URIs and task IDs separately on `subscriptions/listen` streams.

### Serve Over Streamable HTTP

The HTTP server transports are framework-neutral: convert your framework's request to ``HTTPRequest``, pass it to ``StatelessHTTPServerTransport/handleRequest(_:)`` (one shared `Server` for `2026-07-28`) or a per-session ``StatefulHTTPServerTransport`` (for `initialize` clients), and write the returned ``HTTPResponse`` (or construct JSON-RPC error replies with ``HTTPResponse/error(statusCode:_:id:sessionID:headers:)``).

- Both ``StatefulHTTPServerTransport`` (``StatefulHTTPServerTransport/keepAliveInterval``) and ``StatelessHTTPServerTransport`` (``StatelessHTTPServerTransport/keepAliveInterval``) send SSE keep-alive comments every 15 seconds by default; pass `keepAliveInterval: nil` (or a non-positive duration) to disable them.
- Calling ``StatefulHTTPServerTransport/prepare(servingProtocolVersions:)`` (called automatically by ``start(transport:)``) filters configured versions to handshake revisions.
- After disconnect, both HTTP transports still run validators and responders first; serve public discovery routes via ``ServerCardResponder/response(to:)`` and ``ProtectedResourceMetadataResponder/response(to:)`` in your router before session dispatch. Both responders return empty bodies for `HEAD` and `OPTIONS` (and `304 Not Modified` on ``ServerCardResponder``), and ``ProtectedResourceMetadataResponder`` encodes sorted JSON and returns HTTP 500 on encoding failure.

For complete end-to-end walkthroughs, see <doc:StdioServerAndClient>, <doc:HTTPPromptsAndSkills>, <doc:MCPApps>, <doc:LongRunningTasks>, and <doc:LiveResourcesAndSubscriptions>.
