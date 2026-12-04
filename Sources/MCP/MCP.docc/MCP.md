# ``MCP``

Clients and servers for the Model Context Protocol.

## Overview

The package implements MCP for both protocol eras: the `initialize`
handshake (2025-11-25 and earlier) and self-contained requests at
2026-07-28, which carry their protocol version and client capabilities in
`_meta`. One ``Server`` serves both. A ``Client`` discovers a 2026-07-28
server and falls back to the handshake for older servers; see
``Client/ProtocolMode``.

The guides in the repository's
[docs directory](https://github.com/modelcontextprotocol/swift-sdk/tree/main/docs)
cover each feature with compiled examples: the protocol, servers, clients,
protocol versions, migration, testing and troubleshooting.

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
  imports `HTTPTypes`, write `MCP.HTTPRequest` and `MCP.HTTPResponse`.
- **`Tool` and `Prompt`**: `FoundationModels` declares both names. In a file
  that imports both modules, write `MCP.Tool` / `FoundationModels.Tool` and
  `MCP.Prompt` / `FoundationModels.Prompt`.
- **`Empty`**: Collides only with an explicit `import Combine`
  (`Combine.Empty`); `Foundation` and `SwiftUI` do not bring it in. Write
  `MCP.Empty`.

## Topics

### Essentials

- ``Client``
- ``Server``
- ``MCPError``
- ``Implementation``
- ``Value``
- ``ID``
- ``Metadata``

### Server features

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

### Content

- ``ContentBlock``
- ``Role``
- ``Annotations``
- ``Icon``
- ``DataURL``

### Handlers

- ``Server/HandlerContext``
- ``Client/HandlerContext``
- ``Server/AdmissionCheck``
- ``PrincipalResolver``
- ``NotificationHandlerRegistration``
- ``RequestHandle``

### Client features

Elicitation, sampling, and roots. Sampling and roots are deprecated by the
specification (SEP-2577) and remain supported on revisions that include them.

- ``Elicitation``
- ``CreateElicitation``
- ``Sampling``
- ``CreateSamplingMessage``
- ``Root``
- ``ListRoots``

### Notifications and subscriptions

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

### Multi round-trip requests

- ``InputRequest``
- ``InputResponse``
- ``InputRequirement``
- ``ResultType``
- ``RequestStateProtection``
- ``RequestStateCodec``
- ``AESGCMRequestStateCodec``
- ``InvalidRequestStateError``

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

### MCP Apps (extension)

- ``UIResource``
- ``UIResourceMetadata``
- ``UIToolMetadata``
- ``UIExtensionSettings``
- ``AppResourceContents``
- ``AppResourceError``

### Server Cards (extension)

- ``ServerCard``
- ``ServerCardResponder``
- ``ServerCardError``

### Caching

- ``CacheableResult``
- ``CacheHint``
- ``CacheScope``

### Transports

- ``Transport``
- ``TransportWrapper``
- ``TransportSendOptions``
- ``StdioTransport``
- ``HTTPClientTransport``
- ``NetworkTransport``
- ``InMemoryTransport``
- ``HTTPStatusError``
- ``HTTPHeaderName``

### HTTP server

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

### Authorization (client)

- ``OAuthAuthorizer``
- ``OAuthConfiguration``
- ``OAuthTokenStorage``
- ``InMemoryOAuthTokenStorage``
- ``OAuthAccessToken``
- ``OAuthAuthorizationError``
- ``OAuthAuthorizationDelegate``
- ``OAuthTokenExchange``
- ``OAuthSigningKey``
- ``HTTPClientAuthorizer``
- ``HTTPAuthorizationChallenge``
- ``OAuthBearerChallenge``
- ``HTTPChallengeResult``
- ``OAuthScopeSelecting``
- ``DefaultOAuthScopeSelector``
- ``OAuthMetadataDiscovering``
- ``DefaultOAuthMetadataDiscovery``
- ``OAuthProtectedResourceMetadata``

### JSON-RPC and protocol types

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

### Protocol versions

- ``Version``
- ``ProtocolProfile``
