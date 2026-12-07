# ``MCP/Resource``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

A read-only data resource identified by URI that an MCP server exposes to clients.

## Overview

A `Resource` identifies read-only data—such as files, configuration documents, database schemas, or binary blobs—that a ``Server`` shares with clients and language models by URI. Servers can advertise:

- Concrete resources via ``ListResources``
- Parameterized RFC 6570 URI templates via ``ListResourceTemplates`` (``Resource/Template``)
- Resource contents (UTF-8 text or base64-encoded binary) via ``ReadResource``
- Live update notifications via ``ResourceUpdatedNotification`` (delivered over `subscriptions/listen` at `2026-07-28` and `resources/subscribe` at `2025-11-25`)

### Serve Resources, Templates, and Live Updates

Register static resources with ``Server/addResource(_:handler:)`` and RFC 6570 URI templates with ``Server/addResourceTemplate(_:handler:)``. When you omit `capabilities:` on ``Server``, registering resources derives `resources(listChanged: true)` automatically, and installing subscription handlers derives `subscribe: true` as well. Throw ``MCPError/resourceNotFound(uri:message:)`` when a requested URI does not exist:

```swift
let server = Server(name: "config-server", version: "1.0.0")

let settingsURI = "config://app/settings.json"
await server.addResource(
    Resource(
        name: "settings",
        uri: settingsURI,
        title: "Application Settings",
        mimeType: "application/json")
) { _ in
    guard let text = await store.read(settingsURI) else {
        throw MCPError.resourceNotFound(uri: settingsURI)
    }
    return [.text(text, uri: settingsURI, mimeType: "application/json")]
}

try await server.addResourceTemplate(
    Resource.Template(
        uriTemplate: "config://env/{name}",
        name: "environment-config",
        mimeType: "text/plain")
) { uri, variables, _ in
    guard let name = variables["name"], let text = await store.read("config://env/\(name)") else {
        throw MCPError.resourceNotFound(uri: uri)
    }
    return [.text(text, uri: uri, mimeType: "text/plain")]
}

// `subscriptions/listen` (2026-07-28) is built into `Server`; register these two
// handlers so 2025-11-25 handshake clients can also subscribe and unsubscribe.
await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in .init() }

// Broadcast updates to subscribers in both protocol eras:
try await server.notify(ResourceUpdatedNotification.message(uri: settingsURI))
```

For custom URI routing, pagination, or dynamic resource listings, install low-level ``ListResources``, ``ListResourceTemplates``, and ``ReadResource`` handlers directly with ``Server/setHandler(for:_:)``.

### Read and Subscribe from a Client

``Client/subscribeToResource(uri:)`` works identically across both protocol eras, opening a `subscriptions/listen` stream at `2026-07-28` or sending `resources/subscribe` at `2025-11-25`:

```swift
await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { [weak client] message in
    guard let client else { return }
    do {
        let contents = try await client.readResource(uri: message.params.uri).contents
        if case .text(let body)? = contents.first?.body {
            print("Updated \(message.params.uri): \(body)")
        }
    } catch {
        print("Failed to refresh \(message.params.uri): \(error)")
    }
}

let resources = try await client.listResources().resources
let contents = try await client.readResource(uri: "config://app/settings.json").contents
try await client.subscribeToResource(uri: "config://app/settings.json")
```

For a complete runnable walkthrough, see <doc:LiveResourcesAndSubscriptions>.

- SeeAlso: [MCP Resources Specification](https://modelcontextprotocol.io/specification/2025-11-25/server/resources)
