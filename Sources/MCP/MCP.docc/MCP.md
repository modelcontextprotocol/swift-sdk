# ``MCP``

Connect AI models and Swift apps to tools, live data, prompts, skills, and interactive views over the Model Context Protocol.

## Overview

Modern AI applications rarely work in isolation—they query APIs, inspect live configuration, run multi-step workflows, and ask people for confirmation along the way. The **Model Context Protocol (MCP)** gives hosts and servers a single open contract for all of those interactions, so you write a server once and connect it to any compatible AI host, or build a Swift host that talks to any MCP server.

![Model Context Protocol architecture showing a host app using MCP.Client communicating over a transport with an MCP.Server exposing tools, resources, prompts, skills, tasks, and UI views](mcp-overview)

Built with Swift 6 actors and strict concurrency, `MCP` runs across Apple platforms and Linux with zero framework lock-in. On glibc Linux, default builds link `FoundationNetworking` (`libcurl.so.4`); server-only or stdio-only packages can opt out by disabling the default `HTTPClient` package trait (`traits: []`), which omits ``HTTPClientTransport``, OAuth client flows, and ``ServerCard/fetch(from:session:)`` while keeping all server transports, server-side OAuth validation, and ``StdioTransport``. The Static Linux SDK (musl) links `libcurl` statically even with `HTTPClient` enabled.

### Your First Server and Client

Spin up an MCP ``Server`` with a tool and call it from a ``Client`` in just a few lines of Swift—no boilerplate, no manual JSON-RPC wiring:

```swift
import MCP

// InMemoryTransport links both sides in the same process—ideal for trying MCP
// out and writing fast unit tests with no sockets or subprocesses. In a real
// app, swap in StdioTransport (local CLI/desktop hosts) or HTTPClientTransport
// + StatelessHTTPServerTransport / StatefulHTTPServerTransport (remote servers).
let (clientTransport, serverTransport) = InMemoryTransport.makePair()

// 1. Expose a tool on an MCP server.
let server = Server(name: "weather-server", version: "1.0.0")
await server.addTool(
    Tool(
        name: "get_weather",
        description: "Returns the current weather for a city",
        inputSchema: [
            "type": "object",
            "properties": ["city": ["type": "string"]],
            "required": ["city"],
        ],
        annotations: [.readOnly, .openWorld])
) { arguments, _ in
    guard let city = arguments["city"]?.stringValue else {
        return .error("get_weather requires a string argument \"city\"")
    }
    return .text("\(city): 21 °C, sunny")
}
try await server.start(transport: serverTransport)

// 2. Connect a client, discover the tool, and call it.
let client = Client(name: "weather-client", version: "1.0.0")
_ = try await client.connect(transport: clientTransport)

let result = try await client.callTool(name: "get_weather", arguments: ["city": "Cork"])
for forecast in result.content.compactMap(\.textValue) {
    print(forecast) // "Cork: 21 °C, sunny"
}

await client.disconnect()
await server.stop()
```

Swap ``InMemoryTransport`` for ``StdioTransport`` to serve local command-line hosts, or for ``StatelessHTTPServerTransport`` / ``StatefulHTTPServerTransport`` and ``HTTPClientTransport`` to deploy over Streamable HTTP.

### Going Deeper

Once you have a basic server and client running, layer in the capabilities your application needs:

- **Core primitives**: Expose model-invoked actions with ``Tool``, URI-addressed context and real-time subscriptions with ``Resource``, reusable user templates with ``Prompt``, and human-in-the-loop input requests with ``Elicitation``.
- **One API across both protocol eras**: MCP spans both the `initialize` handshake era (`2025-11-25` and earlier) and self-contained stateless requests (`2026-07-28`, carrying protocol version and client capabilities in `_meta`). A single ``Server`` serves both simultaneously, and ``Client`` automatically discovers `2026-07-28` and falls back to `initialize` when connecting to older servers (see ``Client/ProtocolMode``).
- **Transports and authorization**: Run locally over ``StdioTransport``, connect to remote Streamable HTTP services with ``HTTPClientTransport`` (including built-in OAuth 2.1, PKCE, DPoP, and CIMD via ``OAuthAuthorizer``), embed ``StatelessHTTPServerTransport`` or ``StatefulHTTPServerTransport`` in any Swift HTTP framework, or use `NetworkTransport` on Apple platforms.
- **Rich extensions**: Package cryptographically verified agent skills with ``SkillPackage``, orchestrate long-running tools with progress and mid-task elicitation via ``TaskManager`` and ``TaskHandle``, publish sandboxed HTML app views with ``UIResource`` and ``UIToolMetadata``, advertise pre-connection metadata with ``ServerCard``, and bridge directly with Apple's on-device Foundation Models (<doc:FoundationModelsGuide>).

### Learn by Building

Ready to build something end to end? Follow the interactive tutorials in <doc:MCPTutorials>—each backed by a runnable target in `Examples/`:

- <doc:WriteYourFirstTool> — Define your first tool with JSON Schema and annotations and test it in memory.
- <doc:StdioServerAndClient> — Serve your tool over standard I/O and spawn it from a Swift client app.
- <doc:HTTPPromptsAndSkills> — Serve tools, prompts, and verified skills over Streamable HTTP across both protocol eras.
- <doc:LiveResourcesAndSubscriptions> — Serve URI templates and push live updates across both protocol eras.
- <doc:LongRunningTasks> — Report progress and request mid-task user confirmation with ``TaskManager`` and ``TaskHandle``.
- <doc:MCPApps> — Pair tools with sandboxed HTML views and Content Security Policies.
- <doc:FoundationModelsIntegration> — Share `@Generable` tools between an on-device `LanguageModelSession` and an MCP server.

For deeper reference guides with compiled examples (protocol mechanics, servers, clients, protocol versions, migration, testing, and troubleshooting), see the repository's [docs directory](https://github.com/modelcontextprotocol/swift-sdk/tree/main/docs).

### Name Collisions

Several types in `MCP` share short names with other Apple frameworks or common
Swift packages. When a file imports both modules, qualify the type with its
module name:

- **`Method` and `Notification`**: On Apple platforms, `import Foundation` (or
  `import SwiftUI`) brings in `ObjectiveC.Method` and
  `Foundation.Notification`; on Linux, `import Foundation` brings in
  `Foundation.Notification`. An unqualified conformance fails as ambiguous, or
  `enum MyMethod: Method` can fail with the misleading error *"an enum with no
  cases cannot declare a raw type"* because `Method` resolves to Objective-C's
  `OpaquePointer` typealias. Write `MCP.Method` and `MCP.Notification`
  (`Foundation.Notification(name:)` continues to work).
- **`HTTPRequest` and `HTTPResponse`**: `swift-http-types` (`HTTPTypes`)
  declares both names. In a Hummingbird, Vapor, or SwiftNIO adapter that
  imports `HTTPTypes`, write `MCP.HTTPRequest` and `MCP.HTTPResponse`, and copy
  `HTTPTypes.HTTPRequest.authority` into a `Host` header field so
  ``OriginValidator`` runs `Host` validation.
- **`Tool` and `Prompt`**: `FoundationModels` declares both names. In a file
  that imports both modules, write `MCP.Tool` / `FoundationModels.Tool` and
  `MCP.Prompt` / `FoundationModels.Prompt`.
- **`Empty`**: Collides only with an explicit `import Combine`
  (`Combine.Empty`); `Foundation` and `SwiftUI` do not bring it in. Write
  `MCP.Empty`.

## Topics

### Essentials

- <doc:MCPTutorials>
- ``Client``
- ``Server``
- ``MCPError``
- ``Implementation``
- ``Value``
- ``ID``
- ``Metadata``

### Client Features

Elicitation, sampling, and roots. Sampling and roots are deprecated by the
specification (SEP-2577) and remain supported on revisions that include them.

- ``Elicitation``
- ``CreateElicitation``
- ``Sampling``
- ``CreateSamplingMessage``
- ``Root``
- ``ListRoots``

### Server Features

Tools, prompts, resources, argument completion, and logging (logging is
deprecated by the specification, SEP-2577, and remains supported on revisions
that include it).

- ``Tool``
- ``CallTool``
- ``ListTools``
- ``Prompt``
- ``GetPrompt``
- ``ListPrompts``
- ``Resource``
- ``ReadResource``
- ``ListResources``
- ``ListResourceTemplates``
- ``SubscribeToResource``
- ``UnsubscribeFromResource``
- ``ReadResourceDirectory``
- ``Complete``
- ``CompletionReference``
- ``PromptReference``
- ``ResourceReference``
- ``SetLoggingLevel``
- ``LogLevel``

### Protocol Versions

- ``Version``
- ``ProtocolProfile``

### Skills (extension)

- ``Skill``
- ``SkillCatalog``
- ``InMemorySkillCatalog``
- ``SkillPackage``
- ``SkillResource``
- ``SkillDirectoryContents``
- ``LoadedSkill``
- ``SkillsExtensionSettings``
- ``SkillVerificationError``
- ``ListSkills``
- ``GetSkill``

### Tasks (extension)

- ``TaskManager``
- ``TaskStore``
- ``InMemoryTaskStore``
- ``TaskContext``
- ``TaskHandle``
- ``Client/ToolCallSubmission``
- ``TaskSnapshot``
- ``TaskRecord``
- ``TaskStatus``
- ``TaskSupport``
- ``TaskMetadata``
- ``TaskCancelledError``
- ``GetTask``
- ``GetTaskPayload``
- ``ListTasks``
- ``CancelTask``
- ``UpdateTask``

### Server Cards (extension)

- ``ServerCard``
- ``ServerCardResponder``
- ``ServerCardError``

### MCP Apps (extension)

- ``UIResource``
- ``UIResourceMetadata``
- ``UIToolMetadata``
- ``UIExtensionSettings``
- ``AppResourceContents``
- ``AppResourceError``

### Notifications and Subscriptions

- ``InitializedNotification``
- ``CancelledNotification``
- ``ProgressNotification``
- ``ToolListChangedNotification``
- ``PromptListChangedNotification``
- ``ResourceListChangedNotification``
- ``ResourceUpdatedNotification``
- ``RootsListChangedNotification``
- ``LogMessageNotification``
- ``ElicitationCompleteNotification``
- ``TaskStatusNotification``
- ``TaskUpdatedNotification``
- ``SubscriptionsAcknowledgedNotification``
- ``SubscriptionFilter``
- ``OpenSubscriptionStream``
- ``Client/Subscription``

### Multi Round-Trip Requests

- ``InputRequest``
- ``InputResponse``
- ``InputRequirement``
- ``ResultType``
- ``RequestStateProtection``
- ``RequestStateCodec``
- ``AESGCMRequestStateCodec``
- ``InvalidRequestStateError``

### Caching

- ``CacheableResult``
- ``CacheHint``
- ``CacheScope``

### Authorization (Client)

The default store keeps tokens in memory. Signed apps on Apple platforms can persist them
with `KeychainOAuthTokenStorage`.

- ``OAuthAuthorizer``
- ``OAuthConfiguration``
- ``OAuthConfiguration/AuthorizationLimits``
- ``OAuthTokenStorage``
- ``InMemoryOAuthTokenStorage``
- ``OAuthAccessToken``
- ``OAuthAuthorizationError``
- ``OAuthAuthorizationDelegate``
- ``OAuthTokenExchange``
- ``OAuthSigningKey``
- ``HTTPClientAuthorizer``
- ``HTTPAuthorizationChallenge``
- ``OAuthChallenge``
- ``HTTPChallengeResult``
- ``OAuthScopeSelecting``
- ``DefaultOAuthScopeSelector``
- ``OAuthMetadataDiscovering``
- ``DefaultOAuthMetadataDiscovery``
- ``OAuthProtectedResourceMetadata``

### Transports

- ``Transport``
- ``TransportWrapper``
- ``TransportSendOptions``
- ``StdioTransport``
- ``HTTPClientTransport``
- ``InMemoryTransport``
- ``HTTPStatusError``
- ``HTTPHeaderName``

### HTTP Server

- ``HTTPServerTransport``
- ``StatefulHTTPServerTransport``
- ``StatelessHTTPServerTransport``
- ``HTTPRequest``
- ``HTTPResponse``
- ``HTTPRequestValidator``
- ``HTTPValidationContext``
- ``StandardValidationPipeline``
- ``AcceptHeaderValidator``
- ``ContentTypeValidator``
- ``ProtocolVersionValidator``
- ``SessionValidator``
- ``OriginValidator``
- ``BearerTokenValidator``
- ``BearerTokenInfo``
- ``ProtectedResourceMetadataResponder``
- ``SessionIDGenerator``
- ``UUIDSessionIDGenerator``

### JSON-RPC and Protocol Types

- ``Method``
- ``Notification``
- ``NotRequired``
- ``Empty``
- ``Request``
- ``Response``
- ``Message``
- ``Initialize``
- ``DiscoverServer``
- ``Ping``
- ``ProgressToken``
- ``MetaKey``
- ``ExtensionID``
- ``ResultDecodingError``
- ``UnitInterval``
- ``URLElicitationInfo``

### Foundation Models

- <doc:FoundationModelsGuide>

### Content

- ``ContentBlock``
- ``Role``
- ``Annotations``
- ``Icon``

### Handlers

- ``Server/HandlerContext``
- ``Client/HandlerContext``
- ``Server/AdmissionCheck``
- ``Server/ToolRegistration``
- ``Server/PromptRegistration``
- ``Server/ResourceRegistration``
- ``Server/ResourceTemplateRegistration``
- ``Server/CompletionRegistration``
- ``PrincipalResolver``
- ``NotificationHandlerRegistration``
- ``RequestHandle``
- ``RequestTimeout``
- ``RequestTimeoutError``
- ``RetryPolicy``
