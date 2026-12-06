# ``MCP/Root``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

A workspace or filesystem boundary exposed by an MCP client to a server.

## Overview

Roots communicate workspace or filesystem boundaries from a ``Client`` to a ``Server`` so servers understand the scope of filesystem access they may operate on. Unlike tools, resources, and prompts, roots are served by the client:

- Servers send `roots/list` requests to clients.
- Clients respond with their available `Root` entries (`file://` URIs).
- Clients send ``RootsListChangedNotification`` when the set of open roots changes.

> Important: Roots are deprecated by the MCP specification (SEP-2577) and may be removed in the first revision released on or after `2027-07-28`. They remain supported on every revision that includes them. To migrate, pass directories or files in tool arguments, resource URIs, or server configuration.

### Expose Workspace Roots on a Client

Declare `[.roots(listChanged: true)]` and register a handler before connecting:

```swift
let client = Client(
    name: "my-client",
    version: "1.0.0",
    capabilities: [.roots(listChanged: true)])

await client.withRootsHandler {
    [Root(uri: "file:///Users/me/project", name: "project")]
}
try await client.connect(transport: transport)

// Notify the server if the set of open roots changes (2025-11-25 handshake):
try await client.notifyRootsChanged()
```

- SeeAlso: [MCP Roots Specification](https://modelcontextprotocol.io/specification/2025-11-25/client/roots)
