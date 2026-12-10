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

### Configure Timeouts and Retries

Timeouts and automatic retries are opt-in on ``Configuration`` (``Configuration/connectTimeout``, ``Configuration/requestTimeout``, and ``Configuration/retryPolicy``). Pass ``Configuration/Option/connectTimeout(_:)``, ``Configuration/Option/requestTimeout(_:resetsOnProgress:maximumTotalDuration:)`` (backed by ``RequestTimeout``), and ``Configuration/Option/retryPolicy(_:)`` (backed by ``RetryPolicy``) in the configuration array literal:

```swift
let client = Client(
    name: "my-client",
    version: "1.0.0",
    configuration: [
        .connectTimeout(.seconds(10)),
        .requestTimeout(.seconds(30), resetsOnProgress: true, maximumTotalDuration: .seconds(120)),
        .retryPolicy(.exponentialBackoff(maximumAttempts: 3)),
    ])
```

Timed-out connections and requests throw ``RequestTimeoutError`` (excluding time ``HTTPClientTransport`` spends authorizing a request). By default, automatic retries only retry idempotent read and discovery methods; non-idempotent methods such as `tools/call` are not retried automatically while ``RetryPolicy/retriesNonIdempotentMethods`` is `false`.

For per-request control, await a ``RequestHandle`` from ``send(_:)`` with a timeout, or wrap one-off operations—such as an idempotent tool call—in ``withTimeout(_:operation:)`` and ``withRetry(policy:shouldRetry:operation:)``:

```swift
let handle = try await client.send(ListTools.request())
let tools = try await handle.value(timeout: .seconds(15)).tools

let result = try await Client.withRetry(policy: .exponentialBackoff(maximumAttempts: 3)) {
    try await Client.withTimeout(.seconds(10)) {
        try await client.callTool(name: "lookup", arguments: ["id": "42"])
    }
}
```

### Discover Prompts, Resources, Skills, and Views

Once connected, use `Client`'s typed helpers for every MCP feature:

- **Tools**: ``listTools(cursor:)``, ``callTool(name:arguments:meta:)``, ``submitToolCall(name:arguments:meta:)``, ``startToolCall(name:arguments:meta:)``
- **Prompts**: ``listPrompts(cursor:)``, ``getPrompt(name:arguments:)``
- **Resources & subscriptions**: ``listResources(cursor:)``, ``listResourceTemplates(cursor:)``, ``readResource(uri:)``, ``subscribeToResource(uri:)``, ``listen(for:)``
- **Skills**: ``listSkills(cursor:)``, ``loadSkill(_:options:)``, ``getSkill(uri:)``
- **MCP Apps**: ``readAppResource(uri:listing:)``
- **Long-running tasks**: ``submitToolCall(name:arguments:meta:)``, ``taskHandle(for:)``, ``taskHandle(id:)``
- **Timeouts & retries**: ``RequestTimeout``, ``RetryPolicy``, ``RequestTimeoutError``, ``withTimeout(_:operation:)``, ``withRetry(policy:shouldRetry:operation:)``
- **Discovery & raw requests**: ``discoverServer(meta:)``, ``perform(_:)``, ``send(_:)``

For complete end-to-end walkthroughs, see <doc:StdioServerAndClient>, <doc:HTTPPromptsAndSkills>, <doc:MCPApps>, <doc:LongRunningTasks>, and <doc:LiveResourcesAndSubscriptions>.

Saved configurations preserve the 0.12 `strict` key and use `maximum*` names for the
prerelease count and context fields. Missing fields take defaults; invalid counts or
negative/non-finite milliseconds throw `DecodingError.dataCorrupted`.
`RequestTimeout.durationMs` remains required.

`maximumInputRequests` preserves zero as none allowed; round and concurrency counts require at least one.

With ``HTTPClientTransport``, the default initial revision is `nil`. The client
reports the negotiated revision; only handshake negotiation starts a standalone GET.
Direct transport users pass `protocolVersion:` or call `didNegotiate(protocolVersion:)`.
HTTP status, authorizer and modifier failures are wrapped in ``MCPError/transportError(_:)``;
URLSession network failures remain unwrapped `URLError` values. NetworkTransport wraps
connect/send network failures in `MCPError.transportError`, preserving cancellation and
existing MCP errors.
