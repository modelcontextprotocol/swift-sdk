# Migration guide

This guide lists every public API change between 0.12.1 (`a0ae212`) and
1.0.0: the changes that break source code, the changes in behavior and on the
wire, and the new opt-in features. 1.0.0 also contains the fixes merged to
`main` after 0.12.1, up to `234e412`
([Fixes on `main` after 0.12.1](#fixes-on-main-after-0121)). If you are
upgrading from a 1.0.0 prerelease build rather than 0.12.1, see the release
notes for changes between prerelease builds and the final 1.0.0 API. From
1.0.0 on, only a major release breaks source compatibility
([VERSIONING.md](../VERSIONING.md)). The
[summary](#summary) lists every change with what to do, and
[Breaking changes](#breaking-changes) shows the code before and after for
each change that breaks source code.

## Summary

| Area | Change | Action |
|---|---|---|
| Renamed API | 0.12.1 names follow the Swift API Design Guidelines; unavailable tombstones provide a fix-it or message | Apply compiler fix-its or see [Renamed API](#renamed-api) |
| Name collisions & `Notification` | `Method`, `Notification`, `HTTPRequest`, `HTTPResponse`, `Tool`, `Prompt` and `Empty` keep their names; `Notification` drops `Hashable, Codable` and SDK notifications are caseless enums | Qualify `MCP.Method`, `MCP.Notification`, etc. where another module declares the name |
| `meta` | Swift `_meta` properties and initializer labels are renamed to `meta` (wire key `_meta` unchanged); `Ping`, `SubscribeToResource`, `UnsubscribeFromResource`, and `SetLoggingLevel` define `Result` structs with `meta` instead of `Empty` | Apply fix-its on properties; rename `_meta:` arguments to `meta:`; return `.init()` instead of `Empty()` in acknowledgement handlers |
| Handler registration & context | `setHandler(for:_:)` replaces `withMethodHandler`; handlers receive an explicit `Server.HandlerContext` or `Client.HandlerContext`; `Server.currentHandlerContext` is removed | Update handler registrations to take `(params, context)` and call `context.notify(...)` / `context.reportProgress(...)` |
| Notification handlers | `addNotificationHandler(for:_:)` replaces `onNotification` and returns `NotificationHandlerRegistration`; `Client` drops `async` | Update registrations and call `await registration.remove()` to unsubscribe |
| `RequestHandle` | Renamed from `RequestContext`; `requestID` → `id`; adds `progress` and `cancel(reason:)`; awaiting `value` cancels the request if the waiter is cancelled | Update type names; wrap in `Task { try await handle.value }.value` to wait without cancelling |
| Content blocks, roles & annotations | Consolidated `ContentBlock`, `Role` and top-level `Annotations`; `.text(_:)` and `.resource(_:)` unlabeled; `image`/`audio` take `Data`; `Sampling.Message.Content.ContentBlock` `.text`/`.image`/`.audio` carry `annotations` and `meta` (plus `textValue`); `Tool.Annotations` drops `ExpressibleByNilLiteral` | Pass `Data` to `.image`/`.audio`, drop labeled `.text(text:)`/`.resource(resource:)` patterns, bind `(_, _)` or use `.textValue` on sampling blocks, pass `[]` instead of `annotations: nil` |
| `Implementation`, `Client` & `Server` | `Client.Info`/`Server.Info` unified into `Implementation` (`websiteURL`); display metadata (`title`, `description`, `websiteURL`, `icons`) moves to `init(info:)` (`init(name:version:...)` stays as a shorthand); `Client` gains `connectionInfo`, `isConnected`, `waitUntilDisconnected()` | Pass `Implementation(...)` to `Client(info:)`/`Server(info:)` when setting display metadata; read `info.name`/`info.version` |
| `MCPError.code` | `MCPError.code` and `.serverError(code:)` are `MCPError.Code` (`Comparable`, integer-literal) instead of `Int` | Use `.rawValue` where `Int` is needed and `MCPError.Code(rawValue:)` for dynamic integers |
| `MCPError` cases | Frozen case set gains `resourceNotFound`, `headerMismatch`, `missingRequiredClientCapabilities`, `unsupportedProtocolVersion`, `notConnected`, `alreadyConnected`, `requestFinished`; `serverError` carries `data` | Update exhaustive `switch` statements and `serverError` patterns |
| `MCPError` decoding | -32000 and -32001 decode as `serverError`; -32602 with `data.uri` as `resourceNotFound`; without `data.detail`, standard cases drop their own message text; unrepresentable -32042 decodes as `serverError` | Match the new cases, or `error.code == .urlElicitationRequired` for -32042 |
| Capability & protocol flags | Optional `Bool?` flags (`listChanged`, `subscribe`, `isError`, `hasMore`, `isRequired`) became `Bool` defaulting to `false`; explicit `false` re-encodes as absent | Drop optional unwrapping on direct reads; pass `Tools()` instead of `Tools(listChanged: nil)` |
| HTTP server types | `HTTPResponse` is a struct with frozen `Body`; `HTTPServerTransport` protocol added; `HTTPRequest.value(forHeader:)` replaces `header(_:)`; SEP-2243 header constants live on `HTTPHeaderName` and `Tool.HeaderParameter` | Switch on `response.body` and read `response.statusCode` and `response.headers` |
| Admission check | `Server.init(..., admissionCheck:)` replaces `initializeHook`; `Server.start(transport:)` takes only `transport:` | Move admission checks to `Server.init(..., admissionCheck:)` |
| OAuth configuration | Grant factories (`.authorizationCode`, `.clientCredentials`, `.jwtBearer`, `.enterpriseManaged`); `grantType` is `private(set)`; mutable `EndpointOverrides`; `TokenEndpointAuthentication.publicClient`/`.dynamicRegistration`/`.unauthenticated`/`.clientIDMetadataDocument`; `OAuthSigningKey`; `OAuthChallenge`; `OAuthProtectedResourceMetadata`; `OAuthScopeSelecting.selectScopes(challengeScopes:)` takes `Set<String>?`; `Duration` windows; `AccessTokenProvider` returns `OAuthAccessToken?`; `presentAuthorizationURL(_:redirectURI:)` | Build configurations with grant factories and update `TokenEndpointAuthentication`, `OAuthChallenge`, `OAuthScopeSelecting`, and delegate signatures |
| `OAuthAuthorizationError` | Struct with `code` and detail properties; value-taking factories removed (unavailable); 3 codes renamed; `pkceS256Unavailable` removed; 13 new codes (including `metadataUnavailable`); URLs redacted | Build with `OAuthAuthorizationError(code:...)`, match static pattern members and read properties |
| Durations | `TimeInterval` and `Int` millisecond APIs became Swift `Duration`; saved JSON config keys stay `...Ms` | Pass `Duration` values such as `.seconds(60)` or `.milliseconds(3000)` |
| Extension points | `RequestStateCodec` is `async throws`; `SkillCatalog` methods take `context:`; `TaskStore` adds pagination and conditional update; `PrincipalResolver` shared; `serveTasks`/`serveSkills` before `start` | Update custom codecs, skill catalogs and task stores |
| Parameter order | Defaulted parameters moved after required parameters on 10 initializers (`Tool` with `execution:` before `meta:`, `GetPrompt.Result`, `Initialize.Parameters`, `Resource.Content`, `UIResource`, `AppResourceContents`, `TaskSnapshot`, `TaskRecord`, `CreateSamplingMessage.Parameters`, `CreateSamplingMessage.Result`) | Reorder arguments to put defaulted parameters last |
| API that is now internal | `OAuthURLValidator`, `PKCE`, `OAuthAuthorizationCodeFlow`, `OAuthTokenExpirySkew`, `OAuthWWWAuthenticateParsing`, `DefaultOAuthWWWAuthenticateParser`, `challengeParser:`, value-taking `OAuthAuthorizationError` factories, `InMemoryTransport.init(logger:)`, `Server.send(_ response:)`, `RequestHandle.init` | Use `HTTPAuthorizationChallenge.bearerChallenge`/`.dpopChallenge`, `InMemoryTransport.makePair()`, or return from handlers |
| `Client.Capabilities.experimental` | `[String: String]?` became `[String: Value]?` | Pass `Value`s |
| Open structs | `GrantType`, `TokenEndpointAuthentication`, `BearerTokenValidator.Result`, `Elicitation.Mode`, `Elicitation.RequestedSchema.SchemaType`, `CreateElicitation.Result.Action`, `Icon.Theme`, `ToolChoice.Mode`, `OAuthAccessToken.TokenType`, `OAuthTokenExchange.TokenType`, `AESGCMRequestStateCodec.KeyError.Reason` are open structs (`PrivateKeyJWTSigningAlgorithm` removed) | Add a `default` to `switch` statements; drop optional binding on `init(rawValue:)` |
| Unknown kinds | New case `.unknown` on `ContentBlock`, `InputRequest`, `InputResponse`, `CreateElicitation.Parameters`, `CompletionReference`, `Client.HandlerContext.Origin` | Add `.unknown` or `default` to `switch` statements |
| `Client` convenience methods | Return the result type, not a tuple; `startToolCall` replaces the `RequestContext` overload; `Client.initialize()` is unavailable; `complete(...resolvedArguments:)` returns `Complete.Result` | Read the result's properties |
| `Client.connect(transport:)` | Returns `Client.ConnectionInfo`, whose `serverInfo` is optional | Unwrap `serverInfo` |
| Peer result decoding | An undecodable result throws `ResultDecodingError` (separate from `MCPError`) | Catch `ResultDecodingError` to inspect malformed results; use a `Method` with `Result == Value` for raw access |
| `Version.latest` | Unavailable tombstone with fix-it to `Version.latestHandshake` | Rename to `Version.latestHandshake` (or `Version.stateless[0]` for newest overall) |
| `ToolChoice(mode:)` | Optional-mode `init(mode: Mode?)` is unavailable and `ToolChoice.mode` is non-optional `Mode` | Pass a `Mode` (`.auto`, `.required` or `.none`), or use the static presets `.auto`, `.required`, and `.disabled` |
| `Resource.Content` | `body: Resource.Content.Body` (`.text(String)` or `.blob(Data)`) replaces `text` and `blob` | Switch on `body` |
| `Value.data` and `Data` URL helpers | `Value.data` and `Data` RFC 2397 helpers are removed | Remove `case .data` branches; read `stringValue` and parse/format `data:` URLs in application code |
| `HTTPClientTransport` errors | HTTP statuses and OAuth failures are `transportError(HTTPStatusError)` or `transportError(OAuthAuthorizationError)` | Match the typed errors |
| `HTTPClientAuthorizer` | `: Sendable`; `authorizationHeaders(for:method:) async throws`; `prepare(for:session:)`; `handleChallenge(_:session:)`; `didReceiveResponse(headers:for:)` is `async` and gets the answering URL; `maximumAuthorizationAttempts`; `validateEndpointSecurity(for:)` removed | Update custom authorizers; rename `prepareAuthorization(for:session:)` to `prepare(for:session:)` |
| `OAuthTokenStorage` | Replaces `TokenStorage` and `InMemoryTokenStorage` (`InMemoryOAuthTokenStorage`); resource-keyed `async throws` | Use `KeychainOAuthTokenStorage` on Apple platforms or update custom stores; set `endpointOverrides.resource` for persistence |
| `HTTPClientTransport` `requestModifier` | `(URLRequest) -> URLRequest` became `(@Sendable (inout URLRequest) async throws -> Void)?`, `nil` by default | Mutate the request in place and drop `return` |
| `Transport` protocol | `nonisolated logger`; `send(_:options:)`; `async receive()`; seven defaulted hooks; `TransportWrapper`; `HTTPContextProviding` removed | Update custom transports; wrap transports with `TransportWrapper` |
| Async HTTP request validation | `HTTPRequestValidationPipeline` and `validationPipeline:` removed; `validate`, `BearerTokenValidator.TokenVerifier`, `ChallengeScopeProvider`, and `RequirementPredicate` are `async` | Pass `validators:` (defaulting to `defaultValidators`) and mark custom validators `async` |
| `NetworkTransport` | `Heartbeat`, `HeartbeatConfiguration`, `BufferConfiguration` and old 5-arg `init` removed; `ReconnectionConfiguration` uses `.enabled`/`isEnabled`/`maximumAttempts`/`backoffDelay(forAttempt:)`; reconnection off by default; `connect()` and `send(_:options:)` failures throw `MCPError.transportError` wrapping the `NWError` | Use `init(connection:maximumMessageLength:connectTimeout:reconnection:logger:)`; opt in with `.enabled` if needed; match `transportError` instead of a raw `NWError` |
| `MCPError.isResourceTemporarilyUnavailable(_:)` | Removed; transports handle `EAGAIN` internally | Remove calls |
| `Server.waitUntilFinished()` | Renamed from `waitUntilCompleted()` and now `async throws`; `Server.start` throws `alreadyConnected` / `connectionClosed` | Rename and add `try` |
| `Client.withBatch` and `Client.Batch` | `@discardableResult withBatch(isolation:body:)`; `Client.Batch` is a `Sendable` struct whose `add(_:)` returns `RequestHandle` and throws `requestFinished` after return | Trailing-closure calls compile; rename `addRequest(_:)` to `add(_:)` and avoid escaping `Batch` |
| `Server.cancelRequest(_:reason:)` | Removed (unavailable); `requestSampling`, `requestElicitation` and `listRoots` withdraw on task cancellation | Cancel the task awaiting the server-to-client request instead |
| `Response.id` | `Response<M>.id` (and `Identifiable.ID`) changed from `ID` to `ID?` so JSON `"id": null` is distinct from `""` | Unwrap `response.id` where non-optional `ID` is expected |
| Roots, sampling and logging | Deprecated by the specification (SEP-2577); `includeContext` `.thisServer`/`.allServers` deprecated (SEP-2596) | Plan the migration in [rough_edges.md](rough_edges.md#deprecated-by-the-specification) |
| `Server` & `Client` protocol defaults | `Server` serves 2026-07-28 by default; `Client` connects with `.automatic` (`server/discover`, fallback to `initialize`); `Version.supported` lists 2026-07-28 | Opt out with `Version.handshake` / `.handshake` if needed |
| Handlers & responses | Undecodable params fail with -32602; `HandlerContext` operations throw `requestFinished` after return; null-id `result` refused and `""` id distinct from `null`; `Server.start` keeps pre-registered handlers and answers `logging/setLevel` | Update tests checking -32603 or null IDs |
| Client handlers & lifecycle | Run off receive loop (max 4 concurrent server requests); server `ping` answered; stream end fails pending requests with `connectionClosed`; `connect()` on connected client disconnects prior transport; unsupported handshake version throws `internalError`; strict `subscribe` requires `resources.subscribe == true` | Handle `connectionClosed` and declare `[.resources(subscribe: true)]` for strict clients |
| Sampling with tools | `Client.Configuration.maximumContextInclusion` defaults to `.none`; tool-use/result rules and `sampling.tools` checked with -32602 / -32601 | Declare `sampling.tools`; raise `maximumContextInclusion` only if needed |
| OAuth & HTTP redirects | Loopback URLs restricted to loopback peers; canonical RFC 3986 §6 resource URIs; same-origin credentials and redirect security; step-up key includes tool name for `tools/call` | Set `endpointOverrides` for local AS with remote MCP endpoint |
| HTTP & stream transports | Terminated stateful session returns 400/404; Default 16 MiB message limit on stdio/network/HTTP; single-use transports (`connect()` after `disconnect()` throws `connectionClosed`); `HTTPClientTransport` connection limit 64 and SSE on Linux | Create a new transport to reconnect; raise `maximumMessageLength` on stdio, network, or HTTP client transports if needed |
| Exact code-point matching | `ID`, `ProgressToken`, task IDs/owners, `Mcp-Session-Id`, method names, SEP-2243 headers/keys, subscription URIs and `RequestState` audiences compare by exact Unicode scalars | Send matching Unicode scalar spellings |
| Package & platforms | Swift 6.2.3 tools; adds swift-crypto and Yams, drops eventsource; minimums raised to macOS 15, iOS/iPadOS/Mac Catalyst/tvOS 18, watchOS 11, visionOS 2 | Use Xcode 26.2+, resolve packages, raise deployment targets (or stay on 0.12) |

## Breaking changes

### Renamed API

0.12.1 symbols were aligned with the Swift API Design Guidelines. Most 0.12.1
names carry an `@available(*, unavailable)` tombstone with either a compiler
fix-it (`renamed:`) or a targeted diagnostic (`message:`). Where Swift cannot
host a tombstone without colliding or causing overload ambiguity — associated
value labels on enum cases, `_meta:` initializer parameter labels, or
internalized initializers — the table notes the reason.

| 0.12.1 name | 1.0 name | Compiler help |
|---|---|---|
| `Annotations.Audience` | `Role` | fix-it |
| `BearerTokenValidationResult` | `BearerTokenValidator.Result` | fix-it |
| `BearerTokenValidator.TokenValidator` / `tokenValidator:` | `BearerTokenValidator.TokenVerifier` / `tokenVerifier:` | fix-it |
| `Bool`/`Int`/`Double`/`String.init?(_ value: Value, strict:)` | `value.boolValue` / `.intValue` / `.numberValue` (or `.doubleValue`) / `.stringValue` | message |
| `CancelledNotification.Parameters.requestId` | `requestID` | fix-it |
| `Client.Batch.addRequest(_:)` | `add(_:)` (returns `RequestHandle`) | message |
| `Client.Capabilities.Elicitation.URL` | `URLMode` | fix-it |
| `Client.Configuration.init(strict:)` / `.strict` | `init(isStrict:...)` / `.isStrict` | fix-it (`init`); none: shares name with `static .strict` (property) |
| `Client.Info` / `Server.Info` | `Implementation` | fix-it |
| `Client.complete(promptName:...context:)` / `complete(resourceURI:...context:)` | `complete(...resolvedArguments:)` returning `Complete.Result` | message |
| `Client.name` / `.title` / `.version` | `client.info.name` / `.title` / `.version` | message |
| `Client.onNotification(_:handler:)` | `addNotificationHandler(for:_:)` | message |
| `Client.withElicitationHandler(_:)` | `setElicitationHandler(_:)` | message |
| `Client.withMethodHandler(_:handler:)` | `setHandler(for:_:)` | message |
| `Complete.Parameters.ref` | `reference` | fix-it |
| `CreateElicitation.Parameters.FormParameters` / `URLParameters` | `Form` / `URLMode` | fix-it |
| `CreateElicitation.Parameters.URLMode.elicitationId` | `elicitationID` | fix-it |
| `CreateSamplingMessage.ToolChoice.init(mode: Mode?)` | `init(mode: Mode)` | message |
| `Elicitation.RequestSchema` / `.required` | `Elicitation.RequestedSchema` / `.requiredProperties` | fix-it |
| `ElicitationCompleteNotification.Parameters.elicitationId` | `elicitationID` | fix-it |
| `HTTPClientAuthorizer.maxAuthorizationAttempts` | `maximumAuthorizationAttempts` | fix-it |
| `HTTPClientTransport.sseInitializationTimeout` | `sessionIDWaitTimeout: Duration` | message |
| `HTTPClientTransport.init(...streaming:...)` | `opensStandaloneStream` | message |
| `HTTPClientTransport.updateNegotiatedProtocolVersion(_:)` | `didNegotiate(protocolVersion:)` | fix-it |
| `HTTPRequest.header(_:)` | `value(forHeader:)` | fix-it |
| `HTTPValidationContext.httpMethod` / `.isInitializationRequest` | `method` / `isInitializeRequest` | fix-it |
| `AcceptHeaderValidator.Mode.sseRequired` / `.jsonOnly` | `.requiresEventStream` / `.requiresJSON` | fix-it |
| `Implementation.websiteUrl` | `websiteURL` | fix-it |
| `InMemoryTokenStorage` | `InMemoryOAuthTokenStorage` | fix-it |
| `InMemoryTransport.createConnectedPair(logger:)` | `InMemoryTransport.makePair(logger:)` (synchronous) | fix-it |
| `Metadata.init(progressToken:additionalFields:)` | `init(progressToken:fields:)` | fix-it |
| `NetworkTransport.ReconnectionConfiguration.default` | `.enabled` | fix-it (0.12) |
| `NetworkTransport.ReconnectionConfiguration.maxAttempts` / `init(enabled:maxAttempts:backoffMultiplier:)` | `maximumAttempts` (total dial attempts) / `init(isEnabled:maximumAttempts:initialDelay:maximumDelay:multiplier:)` | message (0.12): pass the old retry count plus one |
| `NetworkTransport.ReconnectionConfiguration.backoffMultiplier` | `multiplier` | fix-it (0.12) |
| `NetworkTransport.init(…connectionTimeout:…)` | `connectTimeout:` | none: prerelease only |
| `OAuthConfiguration.RetryPolicy` / `retryPolicy` | `AuthorizationLimits` / `authorizationLimits` | fix-it (0.12) |
| `OAuthConfiguration.enterpriseManaged(...retryPolicy:additionalTokenRequestParameters:)` | Mutate `authorizationLimits` / `additionalTokenRequestParameters` on returned config | none: prerelease only |
| `Server.Configuration.maximumResourceSubscriptions` / `.Option.maximumResourceSubscriptions(_:)` | `maximumSubscriptionsPerStream` / `.Option.maximumSubscriptionsPerStream(_:)` | none: prerelease only |
| `NetworkTransport.ReconnectionConfiguration.enabled` | `isEnabled` | none: shares name with `static .enabled` |
| `NetworkTransport.ReconnectionConfiguration.backoffDelay(for:)` | `backoffDelay(forAttempt:) -> Duration` | message |
| `OAuthAccessToken.isExpired(now:skewSeconds:)` | `isExpired(at:skew: Duration)` | message |
| `OAuthAuthorizationError.metadataDiscoveryFailed` | `protectedResourceMetadataDiscoveryFailed` | fix-it |
| `OAuthAuthorizationError.cimdNotSupported` | `clientIDMetadataDocumentNotSupported` | fix-it |
| `OAuthAuthorizationError.insecureOAuthEndpoint` | `insecureEndpoint` | fix-it |
| `OAuthBearerChallenge` | `OAuthChallenge` (`Hashable`) | fix-it |
| `OAuthChallenge.scope` (`OAuthBearerChallenge.scope`) | `scopes: Set<String>?` | message |
| `OAuthScopeSelecting.selectScopes(challengeScope:scopesSupported:)` | `selectScopes(challengeScopes: Set<String>?, scopesSupported:)` | message (protocol extension tombstone) |
| `OAuthConfiguration.AccessTokenProviderContext.challengedScope` | `challengedScopes: Set<String>?` | message |
| `OAuthConfiguration.EndpointOverrides.none` / `.authorizationServerURL` | `.discovered` / `.authorizationServer` | fix-it |
| `OAuthConfiguration.AuthorizationLimits.maxAuthorizationAttempts` / `maxScopeUpgradeAttempts` | `maximumAuthorizationAttempts` / `maximumScopeUpgradeAttempts` | fix-it |
| `OAuthConfiguration.proactiveRefreshWindowSeconds` | `proactiveRefreshWindow: Duration` | message |
| `OAuthProtectedResourceServerMetadata` | `OAuthProtectedResourceMetadata` (`authorizationServers: [String]?`) | fix-it + message |
| `ProgressToken.integer(_:)` / `.unique()` | `.number(_:)` / `.random` | fix-it / message |
| `Prompt.Argument.required` | `isRequired: Bool` | message |
| `ProtectedResourceMetadataValidator` | `ProtectedResourceMetadataResponder` | fix-it |
| `RequestContext` / `.requestID` | `RequestHandle` / `.id` | fix-it |
| `Resource.Annotations` | `Annotations` (top-level) | fix-it |
| `ResourceSubscribe` / `ResourceUnsubscribe` | `SubscribeToResource` / `UnsubscribeFromResource` (gain `meta`) | fix-it |
| `Sampling.Message.Content.asArray` | `blocks` | fix-it |
| `Sampling.ToolResultContent.toolUseId` | `toolUseID` | fix-it |
| `Server.Configuration.strict` | `isStrict` | none: shares name with `static .strict` |
| `Server.HandlerContext.httpContext` | `httpRequest` | fix-it |
| `Server.name` / `.title` / `.version` | `server.info.name` / `.title` / `.version` | message |
| `Server.onNotification(_:handler:)` | `addNotificationHandler(for:_:)` | message |
| `Server.waitUntilCompleted()` | `waitUntilFinished()` (`async throws`) | fix-it |
| `Server.withMethodHandler(_:handler:)` | `setHandler(for:_:)` | message |
| `SessionIDGenerator.generateSessionID()` | `makeSessionID()` | fix-it |
| `StatefulHTTPServerTransport.httpRequestContext(for:)` / `StatelessHTTPServerTransport.httpRequestContext(for:)` | `httpRequest(for:)` | fix-it |
| `Tool.Content.text(text:...)` / `.resource(resource:...)` | `ContentBlock.text(_:...)` / `.resource(_:...)` | fix-it (construction); none: pattern (matching) |
| `URLElicitationInfo.elicitationId` / `.mode` | `elicitationID` (`mode` removed; always `"url"`) | fix-it / message |
| `Value.init(_:)` | `Value.init(encoding:)` | fix-it |
| `Version.latest` | `Version.latestHandshake` (`Version.stateless[0]` is newest overall) | fix-it |
| `_meta` properties on wire types | `meta` | fix-it |
| `_meta:` initializer labels on wire types | `meta:` | none: `_meta:` label |

%include Examples/Snippets/Guides/Migration.swift migration-renamed

### Name collisions

The SDK keeps short names that other Apple frameworks or Swift packages also
declare: `Method`, `Notification`, `HTTPRequest`, `HTTPResponse`, `Tool`,
`Prompt` and `Empty`. When a file imports both `MCP` and another module that
declares the same name, qualify the type with its module name:

- **`Method` and `Notification`**: On Apple platforms, `import Foundation` (or
  `import SwiftUI`) brings in `ObjectiveC.Method` and
  `Foundation.Notification`; on Linux, `import Foundation` brings in
  `Foundation.Notification`. An unqualified conformance fails as ambiguous, or
  `enum MyMethod: Method` fails with the misleading compiler error *"an enum
  with no cases cannot declare a raw type"* (because `Method` resolved to
  Objective-C's `OpaquePointer` typealias). Write `MCP.Method` and
  `MCP.Notification` (`Foundation.Notification(name:)` continues to work).
  0.12.1 code that already writes `MCP.Method` compiles unchanged.
- **`HTTPRequest` and `HTTPResponse`**: `swift-http-types` (`HTTPTypes`)
  declares both names. In a Hummingbird, Vapor, or SwiftNIO adapter that
  imports `HTTPTypes`, write `MCP.HTTPRequest` and `MCP.HTTPResponse`.
- **`Tool` and `Prompt`**: `FoundationModels` declares both names. Write
  `MCP.Tool` / `FoundationModels.Tool` and `MCP.Prompt` /
  `FoundationModels.Prompt`.
- **`Empty`**: Collides only with an explicit `import Combine`
  (`Combine.Empty`); `Foundation` and `SwiftUI` do not bring it in. Write
  `MCP.Empty`.

`Notification` also drops `Hashable` and `Codable` (keeping `Sendable`), and
the SDK's thirteen notification types (`InitializedNotification`,
`CancelledNotification`, `ProgressNotification`, `ToolListChangedNotification`,
and so on) are now caseless `enum`s matching `Method` types rather than empty
`struct`s.

### `meta`

Every Swift `_meta` property and initializer parameter label is renamed to
`meta` (Swift's API Design Guidelines reserve leading underscores for
implementation details). The JSON wire key remains `"_meta"`, so wire format is
unchanged.

- `_meta` stored properties on wire types that shipped in 0.12.1 carry
  `@available(*, unavailable, renamed: "meta")` tombstones, so property reads
  and writes receive a compiler fix-it.
- Initializer parameter labels (`_meta:` → `meta:`) have no tombstone because
  an unavailable overload with `_meta:` would collide with or make calls
  ambiguous alongside `meta:`. Rename `_meta:` arguments to `meta:` in
  initializer calls.
- `Ping`, `SubscribeToResource`, `UnsubscribeFromResource`, and
  `SetLoggingLevel` now declare dedicated `Result` structs carrying
  `public var meta: Metadata?` instead of aliasing `Empty` (each also provides
  `response(id:meta:)`). Handlers that returned `Empty()` for those methods
  return `.init()` (or `<Method>.Result()`) instead.

### Handler registration and context

Request handlers now receive an explicit context parameter instead of reading a
task-local:

- `Server.withMethodHandler(_:handler:)` and
  `Client.withMethodHandler(_:handler:)` are replaced by
  `setHandler(for:_:)`, which passes `(Parameters, HandlerContext)` and returns
  `Void` (unavailable tombstones with `message:` guide callers).
- `Client.withElicitationHandler(_:)` is replaced by
  `setElicitationHandler(_:)`, taking
  `(CreateElicitation.Parameters, Client.HandlerContext)`. The
  specification-deprecated `withSamplingHandler` and `withRootsHandler` keep
  their names and signatures.
- `Server.currentHandlerContext` is removed (unavailable tombstone). Pass the
  `context` parameter to helper functions as you would a `Logger`; a
  `Task.detached` that captures `context` keeps it.
- `Server.HandlerContext.httpContext` is renamed to `httpRequest` (fix-it), and
  `requestID`, `method`, `meta`, and request-scoped operations live on
  `Server.HandlerContext`.
- Inside a handler, call `context.notify(_:)`, `context.reportProgress(_:total:message:)`,
  `context.log(level:logger:data:)`, `context.requestInput(_:)`,
  `context.requestElicitation(...)`, or `context.requestSampling(...)` so
  messages reach the originating request's stream. Calling top-level
  `Server.notify`, `log`, `requestSampling`, `requestElicitation`, or
  `listRoots` sends without a related request.
- Operations on `Server.HandlerContext` throw `MCPError.requestFinished` after
  the handler returns, and `CancellationError` after the request is cancelled.
- `Client.HandlerContext` carries `origin` (`Origin`: `.request(ID)`,
  `.inputRequest(key:requestID:)`, `.taskInput(key:taskID:)`,
  `.unknown(String)`), `requestID`,
  `method`, `protocolVersion`, `profile`, `serverCapabilities`, `serverInfo`,
  and `meta`.

Before:

```swift
await server.withMethodHandler(CallTool.self) { params in
    if let token = Server.currentHandlerContext?.meta?.progressToken {
        try await server.notify(ProgressNotification.message(
            .init(progressToken: token, progress: 1, total: 2)))
    }
    return .init(content: [.text("Done: \(params.name)")])
}
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-handler-context

### Notification handlers

`Server.onNotification(_:handler:)` and `Client.onNotification(_:handler:)` are
replaced by `addNotificationHandler(for:_:)` (unavailable tombstones with
`message:`). The method returns a `@discardableResult`
`NotificationHandlerRegistration`; call `await registration.remove()` to stop
delivering notifications to that handler. `Client.addNotificationHandler(for:_:)`
is no longer `async` on the actor itself (callers outside the actor still
`await` the actor hop), and removing the last list-changed handler on a
2026-07-28 connection closes the background `subscriptions/listen` stream.

Before:

```swift
await client.onNotification(ToolListChangedNotification.self) { _ in
    await onChange()
}
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-notification-registration

### `RequestHandle`

`RequestContext<Output>` is renamed to `RequestHandle<Output>` (fix-it) and
`requestID` is renamed to `id` (fix-it). `RequestHandle` adds:

- `progress: RequestHandle.Progress` — an `AsyncSequence` of
  `ProgressNotification.Parameters` delivered in order for requests that carry
  a `progressToken` (buffering the newest 64 updates and finishing when the
  response arrives, the request fails or is cancelled, or the connection closes).
- `cancel(reason:) async` — cancels the in-flight request (sending
  `notifications/cancelled` at 2025-11-25 or closing the response stream over
  Streamable HTTP at 2026-07-28).

`RequestHandle.value` cancels the underlying request when the task awaiting it
is cancelled — unlike 0.12.1's passive `Task.value`. Every waiter of the handle
then receives `CancellationError`. To wait on a handle without cancelling the
request if your waiter is cancelled, wrap the await in an unstructured `Task`:
`try await Task { try await handle.value }.value`.

`RequestHandle.init` is now internal (unavailable tombstone on
`init(requestID:requestTask:)`): obtain handles from `Client.send(_:)`,
`Client.startToolCall(...)`, or `Client.Batch.add(_:)`.

Before:

```swift
let context: RequestContext<CallTool.Result> = try await client.send(request)
let id = context.requestID
// In 0.12.1, cancelling the task awaiting `context.value` did not cancel the request.
let result = try await context.value
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-request-handle

### Content blocks, roles and annotations

The separate content, role, and annotation types are unified:

- `ContentBlock` replaces the separate `Tool.Content`,
  `Prompt.Message.Content`, and `Sampling.ToolResultContent.ContentBlock` enums
  (`Tool.Content` and `Prompt.Message.Content` remain public typealiases of
  `ContentBlock`).
- `Role` replaces `Prompt.Message.Role`, `Sampling.Message.Role`, and
  `Annotations.Audience` (`Annotations.Audience` has a fix-it tombstone).
- `Annotations` is now a top-level type (`Resource.Annotations` has a fix-it
  tombstone).
- `ContentBlock.text(_:annotations:meta:)` and
  `.resource(_:annotations:meta:)` take unlabeled first values with defaulted
  `annotations` and `meta`, so `.text("Hello")` is the case itself again.
  Labeled construction (`.text(text:)`, `.resource(resource:)`) and the
  deprecated 0.12 short forms (`.text(_:metadata:)`, `.image(_:_:metadata:)`,
  `.audio(_:_:metadata:)`, etc.) carry unavailable tombstones. Labeled pattern
  matches such as `case .text(text: let s, _, _)` or
  `case .resource(resource: let r, _, _)` fail to compile and must drop the
  label.
- `image` and `audio` on `ContentBlock` and
  `Sampling.Message.Content.ContentBlock` (and `Sampling.Message.Content`
  factories) take unlabeled `Data` instead of a base64 `String` (`data:`). The
  old `data: String` factories carry unavailable tombstones. On the wire, `data`
  still encodes as standard padded base64 (RFC 4648 §4) and decodes leniently
  with respect to ASCII whitespace and omitted trailing `=` padding; URL-safe
  or invalid base64 throws `DecodingError.dataCorrupted`.
- `Sampling.Message.Content.ContentBlock`'s `.text(_:annotations:meta:)`,
  `.image(_:mimeType:annotations:meta:)`, and
  `.audio(_:mimeType:annotations:meta:)` cases (and the matching
  `Sampling.Message.Content` factories) now carry optional `annotations` and
  `meta` matching `ContentBlock` (plus `textValue: String?`), preserving block
  annotations and `_meta` across decode and encode. Pattern matches against
  those cases take `(_, _)` wildcards for `annotations` and `meta` (for example,
  `case .text(let s, _, _)`).
- `.resourceLink(Resource)` replaces the 6-argument
  `resourceLink(uri:name:title:description:mimeType:annotations:)` case
  (unavailable tombstone).
- `Tool.Annotations` drops `ExpressibleByNilLiteral`: omit `annotations:` or
  pass `[]` instead of `annotations: nil`.

> Warning: Positional patterns such as `case .image(let d, let mimeType, _, _)`
> still compile, but `d` now binds `Data` instead of a base64 `String`. Labeled
> patterns such as `case .image(data: let s, ...)` fail to compile and should be
> updated to bind `Data`.

Before:

```swift
let blocks: [Tool.Content] = [
    .text(text: "Hello"),
    .image(data: base64String, mimeType: "image/png", metadata: nil),
]
if case .text(text: let text) = blocks[0] { ... }
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-content-block

%include Examples/Snippets/Guides/Migration.swift migration-content

### `Implementation`

`Client.Info` and `Server.Info` are unified into `Implementation` (both old
aliases have fix-it tombstones), with `websiteUrl` renamed to `websiteURL`
(fix-it):

- `Client.init(info:capabilities:configuration:)` and
  `Server.init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)`
  take `Implementation` for display metadata (`title`, `description`,
  `websiteURL`, and `icons`, whose flat initializer parameters carry unavailable
  tombstones). Shorthand `Client(name:version:...)` and
  `Server(name:version:...)` initializers remain available for the common case.
- `Client.info`, `Client.configuration`, `Server.info`, and `Server.configuration`
  are `nonisolated let`; `Client.capabilities` and `Server.capabilities` are
  actor-isolated `private(set)` (read them with `await` from outside the actor).
- `Server.init`'s `capabilities:` parameter now defaults to `nil`, deriving
  capabilities automatically from handlers registered via `setHandler(for:_:)`.
  Pass explicit `capabilities:` (including `capabilities: []`) to disable
  derivation. See [Omitted server capabilities are derived from handlers](#omitted-server-capabilities-are-derived-from-handlers).
- `name`, `title`, and `version` directly on `Client` and `Server` carry
  unavailable tombstones pointing to `info.name`, `info.title`, and
  `info.version`.
- `Client` exposes connection state through `connectionInfo: ConnectionInfo?`,
  `isConnected: Bool`, and `waitUntilDisconnected() async throws`.

Before:

```swift
let server = Server(name: "docs-server", version: "1.0.0", capabilities: .init(tools: .init()))
let client = Client(name: "docs-client", version: "1.0.0")
let serverName = server.name
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-implementation

### `MCPError.code`

`MCPError.code` and `MCPError.serverError(code:message:data:)` now have type
`MCPError.Code` instead of `Int`. `MCPError.Code` conforms to
`RawRepresentable` (`Int`), `Hashable`, `Comparable`, `Sendable`,
`CustomStringConvertible`, and `ExpressibleByIntegerLiteral`.

- **What still compiles**: `error.code == -32600`, `case -32600:`,
  `case -32099 ... -32000:`, `.serverError(code: -32000, message: "...")`, and
  string interpolation `"\(error.code)"`.
- **What breaks**: passing `error.code` where `Int` is required (read
  `error.code.rawValue`), or passing a dynamic `Int` variable to
  `.serverError(code:)` (construct `MCPError.Code(rawValue: status)`).

> Warning: Positional patterns such as `case let .serverError(code, message, _)`
> still compile when `code` is only interpolated or compared with an integer
> literal, but `code` now binds `MCPError.Code`, not `Int`. Read `code.rawValue`
> if you pass it to an `Int` API.

Before:

```swift
let status: Int = error.code
throw MCPError.serverError(code: status, message: "Failed")
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-error-code

### `MCPError` cases

`MCPError` has seven new cases since 0.12.1, and `serverError` carries the
error's `data`:

| Case | Code | `data` |
|---|---|---|
| `serverError(code:message:data:)` | any `MCPError.Code` | as sent |
| `resourceNotFound(uri:message:)` | -32602 | `{"uri": ...}` |
| `headerMismatch(_:)` | -32020 | `{"detail": ...}` |
| `missingRequiredClientCapabilities(_:message:)` | -32021 | `{"requiredCapabilities": ...}` |
| `unsupportedProtocolVersion(supported:requested:)` | -32022 | `{"supported": [...], "requested": ...}` |
| `notConnected` | -32603 (local only) | `nil` |
| `alreadyConnected` | -32603 (local only) | `nil` |
| `requestFinished` | -32603 (local only) | `nil` |

`data` has a default, so `MCPError.serverError(code: -32050, message: "...")`
still compiles. Patterns and exhaustive `switch` statements do not.

Before:

```swift
switch error {
case .serverError(let code, let message):
    return "\(code) \(message)"
case .parseError, .invalidRequest, .methodNotFound, .invalidParams, .internalError,
    .urlElicitationRequired, .connectionClosed, .transportError:
    return error.localizedDescription
}
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-error-switch

`MCPError.data` returns the `data` member for every case. A server can now
send structured data with an implementation-defined code:

%include Examples/Snippets/Guides/Migration.swift migration-error-data

The cases of `MCPError` are frozen from now on (including `notConnected`,
`alreadyConnected`, and `requestFinished`, which are local lifecycle errors
that replace `internalError` strings and are never decoded from the wire). A
code a later revision adds arrives as `serverError(code:message:data:)`, and
gets a constant in `MCPError.Code`, not a case: compare `error.code` with the
constant, or write `catch MCPError.Code.unsupportedProtocolVersion`.

### `MCPError` decoding

Decoding an error response changed for these codes:

| Code | Previous release | This release |
|---|---|---|
| -32000 | `connectionClosed` | `serverError(code: -32000, message:data:)` |
| -32001 | `transportError(_:)` with an `NSError` | `serverError(code: -32001, message:data:)` |
| -32602 with `data.uri` and no `data.detail` | `invalidParams(_:)` | `resourceNotFound(uri:message:)` |
| -32002 with `data.uri` | `serverError` | `resourceNotFound(uri:message:)` |
| -32020, -32021, -32022 | `serverError` | the new cases |
| -32042 with unrepresentable `data` | decoded `urlElicitationRequired` or failed | `serverError(code: -32042, message:data:)` keeping full `data`; match `error.code == .urlElicitationRequired` |
| -32700, -32600, -32601, -32602 without `data.detail` | the message as the detail: `methodNotFound("Method not found")` | the message less the case's own text: `methodNotFound(nil)`, and `methodNotFound("x")` for "Method not found: x" |
| -32603 without `data.detail` | `internalError(nil)` | `internalError(message)` less the "Internal error: " prefix; a bare "Internal error" stays `internalError(nil)` |

A decoded standard error now equals the error that was sent, and encodes
the same message again; the previous release added the case's text a second
time (`Method not found: Method not found`).

`connectionClosed`, `transportError`, `notConnected`, `alreadyConnected`, and
`requestFinished` are local errors only: transports, `Client`, and `Server`
throw them, and they are never decoded from the wire.

`serverError` and `urlElicitationRequired` now encode their message as given.
The previous release sent `serverError` messages as
`"Server error: <message>"`, which decoding then prefixed again.

### Capability flags

Optional boolean flags across capabilities and protocol results are now
non-optional `Bool` defaulting to `false`:

- `Server.Capabilities.Resources.subscribe`, `.listChanged`
- `Server.Capabilities.Tools.listChanged`
- `Server.Capabilities.Prompts.listChanged`
- `Client.Capabilities.Roots.listChanged`
- `CallTool.Result.isError`
- `Sampling.ToolResultContent.isError`
- `Complete.Result.Completion.hasMore`
- `SubscriptionFilter` list-changed flags
- `Prompt.Argument.isRequired` (renamed from `required`, wire key `"required"`)

Optional-chained reads through an optional parent capability
(`caps.tools?.listChanged == true`) still compile. Direct reads drop optional
unwrapping (`if result.isError`, `if tools.listChanged`), and
`Server.Capabilities.Tools(listChanged: nil)` becomes
`Server.Capabilities.Tools()`. On the wire, `false` encodes as absent (`{}`),
so an explicit `false` received from a peer re-encodes as absent.

Before:

```swift
let tools = Server.Capabilities.Tools(listChanged: nil)
if result.isError == true { ... }
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-capability-flags

### HTTP server types

`HTTPResponse` is now a `struct` rather than an `enum`, with `statusCode: Int`,
`headers: [String: String]`, a frozen `Body` enum (`.empty`, `.data(Data)`,
`.stream(AsyncThrowingStream<Data, any Error>)`), `bodyData: Data?`, and static
factories (`.accepted(headers:)`, `.ok(headers:)`,
`.data(_:statusCode:headers:)`, `.stream(_:headers:)`,
`.error(statusCode:_:id:sessionID:headers:)`).

- New `HTTPServerTransport` protocol adopted by `StatefulHTTPServerTransport`
  and `StatelessHTTPServerTransport`.
- `HTTPRequest.header(_:)` is renamed to `value(forHeader:)` (fix-it), and
  `values(forHeader:)` returns every field line in arrival order.
- SEP-2243 standard request header names live on `HTTPHeaderName` (`mcpMethod`,
  `mcpName`, `mcpParameterPrefix`) and tool header metadata lives on
  `Tool.HeaderParameter` (`Tool.headerParameters()`), while header encoding
  remains internal.

Before:

```swift
switch response {
case .data(let data, let headers):
    write(status: 200, headers: headers, body: data)
case .error(let statusCode, let error, _, let extraHeaders):
    write(status: statusCode, headers: extraHeaders, body: response.bodyData ?? Data())
case .stream(let stream, let headers):
    streamBody(status: 200, headers: headers, stream: stream)
default:
    write(status: response.statusCode, headers: response.headers, body: Data())
}
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-http-server-response

%include Examples/Snippets/Guides/Migration.swift migration-http-response

### Admission check

`Server.start(transport:initializeHook:)` is replaced by `admissionCheck:` on
`Server.init` (unavailable tombstone on the 2-argument `start`), and
`Server.start(transport:)` now takes only `transport:`:

- `Server.AdmissionCheck` is `@Sendable (Server.HandlerContext) async throws -> Void`.
- It runs in the dispatcher before the handler (including custom `Initialize`
  handlers) for `initialize`, every 2026-07-28 request, every sessionless
  handshake request behind `StatelessHTTPServerTransport`, and any handshake
  request received before a session is initialized (such as `ping` or requests
  on a non-strict server). It does not re-run for subsequent requests of an
  initialized handshake session.
- Throwing an `MCPError` sends that error as is; any other error maps to
  `-32600` (`invalidRequest`).

Before:

```swift
let server = Server(name: "restricted", version: "1.0.0", capabilities: .init(tools: .init()))
try await server.start(transport: transport) { clientInfo, _ in
    guard clientInfo.name == "allowed" else {
        throw MCPError.invalidRequest("Client not permitted")
    }
}
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-admission

### OAuth configuration

`OAuthConfiguration` and its supporting OAuth types were reshaped around
grant-specific factories and typed values:

- **Grant factories**: `OAuthConfiguration.init(...)` is unavailable; build a
  configuration with `.authorizationCode(authentication:redirectURI:delegate:)`,
  `.clientCredentials(authentication:)`,
  `.jwtBearer(assertionProvider:authentication:)`, or
  `.enterpriseManaged(...)`, then mutate optional properties (`var`) as needed.
  `grantType` is `private(set)`, and `EndpointOverrides` / `AuthorizationLimits`
  properties are mutable `var`s (`Hashable`).
- **`TokenEndpointAuthentication`**: `.none(clientID:)` is unavailable; use
  `.publicClient(clientID:)` for a pre-registered public client,
  `.dynamicRegistration` for dynamic client registration (RFC 7591),
  `.unauthenticated` when no client authentication or registration is used (the
  default for `.jwtBearer`), or `.clientIDMetadataDocument(_:)` for a Client ID
  Metadata Document URL (SEP-991).
- **`private_key_jwt` and signing keys**: `OAuthSigningKey` (`P256.Signing.PrivateKey`
  and, on Apple platforms, `SecureEnclave.P256.Signing.PrivateKey` conform)
  signs DPoP proofs and `private_key_jwt` assertions. Use
  `.privateKeyJWT(clientID:key:lifetime:)` (signing ES256 with `aud` set
  to the issuer when known) or `.privateKeyJWT(clientID:assertionProvider:)`
  (`ClientAssertionProvider` receiving `ClientAssertionContext` with `issuer`).
  `PrivateKeyJWTSigningAlgorithm` (unavailable tombstone) and
  `PrivateKeyJWTAssertionError` are removed; `DPoP.init(key:)` takes any
  `OAuthSigningKey` directly (use `DPoP.ephemeral()` for a fresh software key).
- **Protected resource metadata**: `OAuthProtectedResourceServerMetadata` is
  merged into `OAuthProtectedResourceMetadata` (fix-it tombstone with message)
  with RFC 9728 §2 fields; `authorizationServers` changed from `[URL]` to
  `[String]?`.
- **Tokens and providers**: `OAuthAccessToken` adds `Hashable`, explicit
  `CodingKeys`, `keyThumbprint`, a defaulted `init(value:...)`, case-insensitive
  `tokenType: OAuthAccessToken.TokenType` (`.bearer`, `.dpop`), and
  `isExpired(at:skew: Duration)`. `AccessTokenProvider` now returns
  `OAuthAccessToken?` (enabling proactive refresh) and receives
  `AccessTokenProviderContext` with `challengedScopes: Set<String>?`.
  `OAuthTokenExchange.Response` is `Codable`, has a public initializer, and
  exposes `expiresIn: Duration?`.
- **Delegate, challenges, and scope selection**:
  `OAuthAuthorizationDelegate.presentAuthorizationURL(_:redirectURI:)` now
  receives `redirectURI: URL`, `OAuthBearerChallenge` is renamed to
  `OAuthChallenge` (`Hashable`, fix-it tombstone) with `scopes: Set<String>?`
  replacing `scope`, `OAuthScopeSelecting.selectScopes` takes
  `challengeScopes: Set<String>?`, and `HTTPChallengeResult`'s `shouldRetry` /
  `isDPoPNonceRetry` are immutable `let` properties.
- **Renamed configuration members**: `EndpointOverrides.none` → `.discovered`,
  `authorizationServerURL` → `authorizationServer`, `RetryPolicy` →
  `AuthorizationLimits`, `retryPolicy` → `authorizationLimits`,
  `maxAuthorizationAttempts`/`maxScopeUpgradeAttempts` → `maximum...`, and
  `proactiveRefreshWindowSeconds` → `proactiveRefreshWindow: Duration`.

Before:

```swift
let config = OAuthConfiguration(
    grantType: .authorizationCode,
    authentication: .none(clientID: ""),
    authorizationRedirectURI: redirectURI,
    authorizationDelegate: delegate,
    proactiveRefreshWindowSeconds: 60
)
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-oauth-configuration

### `OAuthAuthorizationError`

`OAuthAuthorizationError` is a `struct`, modeled on Foundation's `URLError`.
Its `code` says what failed, and properties carry the details: `statusCode`,
`oauthError`, `context`, `url`, `clientID`, `detail`, `expected` and `actual`.

- **Matching**: Each error code has a static pattern member on
  `OAuthAuthorizationError` (such as `.dpopRequired` or `.tokenRequestFailed`)
  that matches by `code` alone. A pattern that binds associated values does not
  compile; match the static member or `error.code` and read the properties.
- **Constructing**: The 14 value-taking 0.12.1 static factories (such as
  `tokenRequestFailed(statusCode:oauthError:)`, `invalidResourceURI(_:)`,
  `privateIPAddressBlocked(context:url:)`, etc.) are removed with unavailable
  tombstones. Construct errors with
  `OAuthAuthorizationError(code:statusCode:oauthError:context:url:clientID:detail:expected:actual:)`.
- **Renamed codes** (both static members and raw values, with fix-it
  tombstones):
  - `metadataDiscoveryFailed` → `protectedResourceMetadataDiscoveryFailed`
  - `cimdNotSupported` → `clientIDMetadataDocumentNotSupported`
  - `insecureOAuthEndpoint` → `insecureEndpoint`
- **Removed codes**: `pkceS256Unavailable` (unavailable tombstone — PKCE S256
  is always available via `swift-crypto`) and `cryptographyUnavailable` (removed
  along with `PrivateKeyJWTAssertionError`).
- **New codes**: thirteen codes are new (`authorizationResponseIssuerMismatch`,
  `authorizationResponseMissingIssuer`, `assertionProviderMissing`,
  `issuedTokenTypeMismatch`, `authorizationServerNotConfigured`,
  `assertionAudienceMismatch`, `dpopRequired`, `dpopAlgorithmUnsupported`,
  `authorizationEndpointMissing`, `authorizationEndpointInvalid`,
  `registrationRequestFailed`, `registrationResponseInvalid`, and
  `metadataUnavailable`).
- `statusCode` is `Int?` (`nil` when the response is not an HTTP response).
  Error descriptions, debug descriptions, and mirrors redact URL user
  information, queries, and fragments, and `.authorizationResponseStateMismatch`
  intentionally leaves `expected` and `actual` empty so CSRF state tokens are
  not stored or logged. `HTTPClientTransport` throws `OAuthAuthorizationError`
  wrapped in `MCPError.transportError(_:)` ([HTTP client errors](#http-client-errors)).
  More codes can appear in a minor release, so a `switch` needs a `default`.
  See [Authorization](#authorization).

Before:

```swift
} catch OAuthAuthorizationError.tokenRequestFailed(let status, let error) {
    return "Token request failed: \(status) \(error ?? "")"
}
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-oauth-error

### Durations

APIs that took `TimeInterval` seconds or `Int` milliseconds now take Swift's
`Duration`:

| Area | 0.12.1 | 1.0 |
|---|---|---|
| `HTTPClientTransport` | `sseInitializationTimeout: TimeInterval` | `sessionIDWaitTimeout: Duration` |
| `StatefulHTTPServerTransport` | `retryInterval: Int?` (ms) | `retryInterval: Duration?` |
| `NetworkTransport` | `ReconnectionConfiguration.backoffDelay(for:) -> TimeInterval` | `backoffDelay(forAttempt:) -> Duration` |
| `OAuthConfiguration` | `proactiveRefreshWindowSeconds: TimeInterval` | `proactiveRefreshWindow: Duration` |
| `OAuthAccessToken` | `isExpired(now:skewSeconds: TimeInterval)` | `isExpired(at:skew: Duration)` |
| `TokenEndpointAuthentication` | `lifetime: TimeInterval` | `privateKeyJWT(clientID:key:lifetime: Duration)` |
| New 1.0 APIs | — | `ServerCardResponder(maxAge: Duration)`, `CacheHint`, `TaskMetadata`/`TaskSnapshot`/`TaskRecord` `timeToLive` and `pollInterval`, `Client.Configuration.discoveryTimeout`, `Client.Configuration.TaskOptions`, `TaskManager.Configuration` |

Saved JSON configurations (`Client.Configuration`,
`Client.Configuration.TaskOptions`, `TaskRecord`, `CacheHint`) keep their
whole-millisecond `...Ms` JSON keys (`discoveryTimeoutMs`, `ttlMs`,
`pollIntervalMs`, etc.) so previously persisted JSON continues to decode.

### Extension points

- **`RequestStateCodec`**: `seal(_:)` and `unseal(_:)` are now `async throws`
  so implementations can call remote KMS or HSM services.
  `RequestStateProtection.unprotected` and `isEnabled` replace nilable setups,
  and `AESGCMRequestStateCodec.init(keys:)` throws
  `AESGCMRequestStateCodec.KeyError` (a struct with open `Reason`).
- **`SkillCatalog`**: Every method (`listSkills`, `skill`, `readResource`,
  `readDirectory`, `listResources`) now takes `context: Server.HandlerContext`
  for per-request authorization and scoping.
- **`TaskStore`**: Adds `records(owner:startingAt:limit:)` for store-level
  pagination and `update(_:ifUnchangedFrom:)` for atomic conditional updates
  (both have default implementations; `TaskManager` retries on conflict).
- **`PrincipalResolver`**: Shared async struct
  (`PrincipalResolver { context in ... }`) used by both
  `RequestStateProtection` and `TaskManager`.
- **Registration order**: Call `serveTasks(with:)`,
  `serveSkills(from:listsInResources:)`, and
  `serveAppResources(_:listsInResources:)` before `Server.start(transport:)`.
  Calling any of them while the server is running traps with a precondition.
  They always advertise their extension, including with explicit capabilities.

### Parameter order

Initializers that placed defaulted parameters before required parameters were
reordered so required parameters come first and defaulted parameters come last:

- `Tool.init(name:description:inputSchema:title:annotations:outputSchema:icons:execution:meta:)` (unavailable tombstone for `title:` before `description:`; `execution:` moved before `meta:`)
- `GetPrompt.Result.init(messages:description:meta:)` (unavailable tombstone for `description:` before `messages:`)
- `Initialize.Parameters.init(capabilities:clientInfo:protocolVersion:)` (unavailable tombstone for `protocolVersion:` first)
- `CreateSamplingMessage.Parameters.init(messages:maxTokens:modelPreferences:systemPrompt:includeContext:temperature:stopSequences:tools:toolChoice:metadata:meta:)` (unavailable tombstone for `maxTokens:` after defaulted parameters)
- `CreateSamplingMessage.Result.init(model:role:content:stopReason:meta:)` (unavailable tombstone for `stopReason:` before `role:` and `content:`)
- `Resource.Content.init(uri:body:mimeType:meta:)`
- `UIResource.init(uri:name:body:title:description:ui:)` and `init(uri:name:html:title:description:ui:)`
- `AppResourceContents.init(uri:html:content:ui:)`
- `TaskSnapshot.init(taskID:status:createdAt:statusMessage:...)`
- `TaskRecord.init(id:protocolVersion:method:createdAt:owner:timeToLive:pollInterval:status:...)`

### API that is now internal

Implementation helpers that only the SDK and its tests call are no longer
public. Every removed 0.12.1 symbol keeps an `@available(*, unavailable)`
tombstone with a message except `InMemoryTransport.init(logger:)`, where the
compiler's inaccessible-initializer diagnostic already explains the change.
`OAuthMetadataDiscovering` and `DefaultOAuthMetadataDiscovery` remain `public`.

| 0.12.1 symbol | Replacement |
|---|---|
| `OAuthURLValidator` (and `urlValidator:` parameters) | None needed; the SDK checks OAuth URLs itself |
| `PKCE` | None needed; `OAuthAuthorizer` generates PKCE values itself |
| `OAuthAuthorizationCodeFlow` | `OAuthAuthorizer` runs the flow; present URLs via `OAuthAuthorizationDelegate` |
| `OAuthTokenExpirySkew` | `OAuthAccessToken.isExpired(at:skew:)` defaults to `.seconds(30)` |
| `OAuthWWWAuthenticateParsing`, `DefaultOAuthWWWAuthenticateParser`, `OAuthAuthorizer.init(...challengeParser:...)` | Read `HTTPAuthorizationChallenge.bearerChallenge` or `.dpopChallenge` directly |
| Value-taking `OAuthAuthorizationError` static factories (14 tombstones) | Build with `OAuthAuthorizationError(code:...)`; match static pattern members and read properties |
| `InMemoryTransport.init(logger:)` | `InMemoryTransport.makePair(logger:)` |
| `Server.send(_ response:)` | Return the result from the request handler |
| `RequestHandle.init(requestID:requestTask:)` | `Client.send(_:)`, `Client.startToolCall(...)`, or `Client.Batch.add(_:)` |

### `Client.Capabilities.experimental`

`experimental` takes JSON values, as `Server.Capabilities.experimental` does.
Both capability structs also gained `extensions` (SEP-2133).

Before:

```swift
let capabilities = Client.Capabilities(experimental: ["com.example/feature": "enabled"])
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-experimental

A string literal is still a valid `Value`, so dictionary literals of strings
compile; variables of type `[String: String]` do not.

### Open structs

These enums became structs with one static member per former case, so that a
minor release can add values (`VERSIONING.md`):

| Type | Why it grows |
|---|---|
| `OAuthConfiguration.GrantType` | `.jwtBearer` is new; device code (RFC 8628) is a likely next one |
| `OAuthConfiguration.TokenEndpointAuthentication` | The IANA registry has more methods |
| `OAuthAccessToken.TokenType` | `.bearer` and `.dpop`; case-insensitive equality |
| `OAuthTokenExchange.TokenType` | RFC 8693 token type URIs |
| `BearerTokenValidator.Result` | Server-side DPoP adds results |
| `Elicitation.Mode` | `url` arrived at 2025-11-25 |
| `Elicitation.RequestedSchema.SchemaType` | Currently `"object"`; open to future root schema types |
| `CreateElicitation.Result.Action` | Evolving elicitation actions beyond `accept`/`decline`/`cancel` |
| `Icon.Theme` | Preserves unknown theme strings losslessly instead of decoding as `nil` |
| `AESGCMRequestStateCodec.KeyError.Reason` | Key validation error reasons on the `KeyError` struct |
| `CreateSamplingMessage.ToolChoice.Mode` | Follows the vocabularies of model APIs |

`.clientSecretBasic(clientID:clientSecret:)`, `.valid(info)`, `.url`, `.accept`, `.light` and the
others are written as before, and `==` works as before. A `switch` needs a
`default`. A pattern that binds associated values does not compile:
`TokenEndpointAuthentication` has `clientID` and `methodName`, and
`BearerTokenValidator.Result`, which verifiers return, has `tokenInfo`, the
`BearerTokenInfo` of a `.valid(info)` result. `init(rawValue:)` on open string
structs (`Elicitation.Mode`, `SchemaType`, `Action`, `Icon.Theme`,
`ToolChoice.Mode`, `KeyError.Reason`, etc.) is no longer optional, and wire
types decode values the SDK does not know instead of failing.
`CreateElicitation.Parameters.URLMode.mode` (`let mode: Elicitation.Mode`,
always `.url`) and `CreateElicitation.Parameters.Form.mode`
(`let mode: Elicitation.Mode?`, `.form` or `nil`) are read-only constants
validated on decode; `Form.init` takes `includesMode: Bool = false` instead of
`mode: Elicitation.Mode?` (unavailable tombstone for `Form.init(..., mode: ...)`).

%include Examples/Snippets/Guides/Migration.swift migration-open-struct

### Unknown kinds

These enums have a new case for a kind the SDK does not know, so that a client
or server talking to a peer on a later revision decodes the message instead of
failing it:

| Enum | New case | Before |
|---|---|---|
| `ContentBlock`, `Sampling.Message.Content.ContentBlock` | `.unknown(type:_:)`: the `type` and the whole block as received | the whole result failed to decode |
| `InputRequest` | `.unknown(method:params:)`; the client fulfills it with the handler registered for the method | the input-required result failed to decode |
| `InputResponse` | `.unknown(_:)`: a result of another shape | decoded as a sampling result, and failed |
| `CreateElicitation.Parameters` | `.unknown(mode:_:)` | the request failed to decode |
| `CompletionReference` | `.unknown(type:_:)`: the `type` and the whole reference object as received | `completion/complete` failed to decode |
| `Client.HandlerContext.Origin` | `.unknown(_:)`: an origin added in a later revision (such as a view-host bridge) | frozen 3-case enum |

An unknown block or elicitation `params` encodes back to the same JSON value as
received, except that a number is read as an `Int` or a `Double`, so one
outside their range or precision is rounded. The bytes can differ: key order,
whitespace, string escapes and number formatting may change. An unknown
`InputRequest` is written back with only its `method` and `params`, and with
`"params": {}` when it had none. An exhaustive `switch` needs the new case or a
`default`; these enums gain no other case in 1.x.

### Client convenience methods

`listTools`, `listPrompts`, `listResources`, `listResourceTemplates`,
`callTool`, `getPrompt`, `readResource`, and `complete` return the request's
result (`ListTools.Result`, `CallTool.Result`, `Complete.Result`, and so on)
instead of a tuple or an array. The results have the tuples' labels as
properties (`tools`, `nextCursor`, `content`, `isError`, `description`,
`messages`, `completion`), so `try await client.listTools().tools` compiles
unchanged; destructuring does not. The results also carry what the tuples
dropped: `structuredContent`, `meta`, `timeToLive` and `cacheScope`.
`readResource` returns `ReadResource.Result`; its `contents` is the former
array. `complete(promptName:argumentName:argumentValue:resolvedArguments:)` and
`complete(resourceURI:argumentName:argumentValue:resolvedArguments:)` rename
`context:` to `resolvedArguments:` (unavailable tombstones).

Before:

```swift
let (content, isError) = try await client.callTool(name: "echo", arguments: ["text": "hi"])
let (tools, nextCursor) = try await client.listTools()
```

After:

%include Examples/Snippets/Guides/Migration.swift migration-client-results

The synchronous `callTool` overload that returned a
`RequestContext<CallTool.Result>` is now `startToolCall(name:arguments:meta:)`
returning `RequestHandle<CallTool.Result>`, so a call no longer needs a type
annotation to pick it. The deprecated `Client.initialize()` is unavailable:
`connect(transport:)` initializes.

### `Client.connect(transport:)`

`connect(transport:)` returns a `Client.ConnectionInfo` instead of an
`Initialize.Result`: `protocolVersion`, `capabilities`, `serverInfo`,
`instructions` and `isStateless`. At 2026-07-28 `serverInfo` is `nil` when the
server sent no `io.modelcontextprotocol/serverInfo`. Read these properties from
the returned value or from `Client.connectionInfo`.

%include Examples/Snippets/Guides/Migration.swift migration-connection-info

`setLoggingLevel(_:)` on a 2026-07-28 connection sets `Client.logLevel`,
which every request carries in `_meta`, instead of changing
`configuration.logLevel`.

### `Resource.Content`

`Resource.Content` replaces its stored `text: String?` and `blob: String?`
properties with `body: Resource.Content.Body` (`.text(String)` or
`.blob(Data)`), and exposes `Resource.Content(uri:body:mimeType:meta:)`
alongside the `.text(...)` and `.binary(...)` factories. `text` and `blob` are
marked `@available(*, unavailable)` with compiler diagnostics pointing to
`body`.

Per the MCP specification, a resource contents item with both `text` and
`blob`, with neither, or with a `blob` that is not standard RFC 4648 §4 base64
(including URL-safe `-` and `_`) throws `DecodingError.dataCorrupted` and
fails decoding of the containing result, including embedded resources.

### `Value.data`

`Value.data(mimeType:_:)` is removed so `Value` represents only the JSON data
model. Every JSON string, including `data:` URLs, now decodes as
`Value.string` and arrives as sent rather than being rewritten as base64. The
0.12.1 RFC 2397 helpers (`Data.isDataURL(string:)`, `Data.parseDataURL(_:)`
and `Data.dataURLEncoded(mimeType:)`) are also removed: MCP carries binary
content in typed `Data` fields (`ContentBlock.image(_:mimeType:)`,
`ContentBlock.audio(_:mimeType:)`, `Resource.Content.Body.blob(_:)`) and keeps
`data:` URLs (such as `Icon.src`) as opaque strings.

`Value.dataValue`, `Data.isDataURL(string:)`, `Data.parseDataURL(_:)` and
`Data.dataURLEncoded(mimeType:)` are marked `@available(*, unavailable)` with
compiler diagnostics. Remove `case .data` branches from `switch` statements
over `Value`, read `stringValue` directly, and parse or format `data:` URLs in
application code if needed:

%include Examples/Snippets/Guides/Migration.swift migration-data-url

> On Apple platforms, if you decode a `data:` URL with Foundation's
> `Data(contentsOf:)` (it returns only the raw bytes, not the media type, and
> is not supported for `data:` URLs on Linux), check
> `url.scheme?.lowercased() == "data"` and bound the input length first so
> untrusted input cannot trigger local file or network reads. When formatting a
> `data:` URL, validate `mimeType` against trusted `type/subtype` tokens rather
> than interpolating untrusted input (a `,` ends the RFC 2397 header early).

### HTTP client initialization and negotiation

`HTTPClientTransport` has one initializer, with this parameter order:
`endpoint`, `configuration`, `maximumMessageLength`, `opensStandaloneStream`,
`sessionIDWaitTimeout`, `protocolVersion`, `authorizer`, `requestModifier`, `logger`.
The 0.12.1 initializer (`streaming:`, `sseInitializationTimeout:`, a returning
`requestModifier`) is unavailable, with a message pointing to it. `requestModifier`
is optional and defaults to `nil`; both the labeled closure and trailing-closure
forms work, as does passing an optional closure variable.

HTTPClientTransport leaves URLSession `URLError` values unwrapped for caller retry
policies; HTTP status, authorizer and request-modifier failures are wrapped in
`MCPError.transportError(_:)`.

`protocolVersion` now defaults to `nil`; when omitted, the public read-only
property stays nil until negotiation. `connect()` does not start a standalone GET task while it
is unknown. `Client` starts it by reporting a handshake revision; stateless
negotiation never starts it, including after slow discovery. An explicit handshake
revision still starts it in `connect()`. The session-ID timeout begins when that
task starts, and negative values clamp to zero.

Pre-negotiation POST headers retain their old behavior: `_meta` wins, otherwise
the explicit/negotiated revision is used, with `Version.latestHandshake` as the
fallback. Direct users sending raw `initialize` must pass `protocolVersion:` or
call `didNegotiate(protocolVersion:)` themselves to enable the standalone stream.

### HTTP server parity

`HTTPResponse.error(statusCode:_:id:sessionID:headers:)` replaces the `extraHeaders:`
label, with an unavailable rename tombstone for the 0.12 API. For example:

```swift
let response = HTTPResponse.error(
    statusCode: 405, .invalidRequest("Method Not Allowed"),
    headers: ["Allow": "GET, HEAD, OPTIONS"])
```

The prerelease `StatelessHTTPServerTransport.maximumBufferedMessages` constant is now
internal; the live buffer remains 1,024 messages. Stateful GET and POST SSE streams now
send keep-alive comments every 15 seconds; pass `keepAliveInterval: nil` to disable them.
Non-positive keep-alive intervals normalize to nil; negative retry intervals omit the retry
field, while zero remains immediate reconnection.

Stateful `prepare(servingProtocolVersions:)` filters the server's configured versions to
handshake revisions for validation and -32022 responses. Stateful POST validator errors
now echo the request ID. After `disconnect()`, the stateless transport runs its validators
and responders before answering 404, as the stateful transport already did, so a caller
they reject gets the same answer from a stopped transport as from a live one.

Server-card HEAD, 304 and OPTIONS responses now use `.empty` bodies; HEAD keeps
Content-Length. Protected resource metadata uses sorted, unescaped JSON, adds
`response(to:)`, supports HEAD and OPTIONS, returns 405 with Allow for unsupported methods,
and returns 500 on encoding failure instead of an empty 200.

### HTTP client errors

`HTTPClientTransport` throws `MCPError.transportError(_:)` with a typed error
where it threw `MCPError.internalError` with a message:

| Failure | Before | After |
|---|---|---|
| HTTP status without a JSON-RPC answer | `internalError("Bad request")`, `("Session expired")`, `("Too many requests")`, ... | `transportError(HTTPStatusError)`: `statusCode`, `headers`, `isSessionExpired` |
| 401 or 403 without an authorizer, or after the retries | `internalError("Authentication required")`, `("Access forbidden")` | `transportError(HTTPStatusError)` with 401 or 403 |
| OAuth | `internalError("Authorization flow failed: …")` | `transportError(OAuthAuthorizationError)`, or the error of a custom `HTTPClientAuthorizer`; a `CancellationError` from the authorizer is thrown as is |

The descriptions changed, so match on the error rather than its text:

- The prefix is `Transport error: ` where it was `Internal error: `.
- An HTTP status reads as before (`Bad request`, `Session expired`, `Too many
  requests`, ...), except a 405 with `opensStandaloneStream: true`, which reads
  `Method not allowed` instead of `Server does not support streaming`, and an
  unlisted status, which reads `Unexpected HTTP response: <status>` without the
  content type in parentheses.
- An `OAuthAuthorizationError` reads as its redacted description, without
  `Authorization flow failed: `. Other transport and custom authorizer errors
  use the SDK's redacted summary (for example `URLError(code: -1009)` or the
  Swift type name for custom `Error` types) rather than echoing arbitrary
  `localizedDescription` text.

The error's `code` is -32001 instead of -32603. A server handler that calls
another server through a `Client` and lets such an error propagate now answers
its own caller with -32001 and `Transport error: …` instead of -32603; catch it
and throw the error the caller should see.
The `debugDescription` of `HTTPStatusError` names the response headers
without their values, so logging the error does not print cookies or
authentication challenges; read the values from `headers`.

%include Examples/Snippets/Guides/Migration.swift migration-http-errors

### `HTTPClientAuthorizer`

`HTTPClientAuthorizer` is no longer class-bound (`Sendable`, not
`AnyObject`): classes, structs, and actors can conform (an actor declares
`maximumAuthorizationAttempts` `nonisolated`).

- `authorizationHeader(for endpoint: URL) -> String?` is replaced by
  `authorizationHeaders(for url: URL, method: String) async throws -> [String: String]`,
  so an authorizer can load tokens asynchronously and sign each request (a DPoP
  proof covers the method and the URL). Return `["Authorization": value]` where
  the old method returned `value`, and `[:]` for `nil`. The transport sets
  these headers after `requestModifier`, for the final URL and method, and
  calls the method again on every same-origin redirect; returned headers
  replace any of the same name. A thrown error fails the request with
  `transportError(_:)` carrying that error.
- `prepareAuthorization(for:session:)` is renamed to
  `prepare(for endpoint: URL, session: URLSession) async throws`, with an empty
  default implementation. **Rename it in custom authorizers**: a type that
  still implements `prepareAuthorization(for:session:)` continues to compile
  because of the default, but the transport will never call it. Errors thrown
  by `prepare(for:session:)` now fail the request with
  `MCPError.transportError(_:)` (`CancellationError` is thrown as is), where
  the previous release ignored them; `OAuthAuthorizer.prepare` still ignores
  failed proactive renewals itself.
- `handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws -> HTTPChallengeResult`
  replaces `handleChallenge(statusCode:headers:endpoint:operationKey:session:)`
  and `handleChallenge(statusCode:headers:endpoint:operationKey:sentAuthorization:session:)`.
  `HTTPAuthorizationChallenge` carries `statusCode`, `headers`, `endpoint`,
  `operationKey`, `sentAuthorization`, `value(forHeader:)`, `bearerChallenge`,
  and `dpopChallenge`, and redacts header values, `sentAuthorization`, and URL
  userinfo, query, and fragment in its descriptions and mirror.
  `HTTPChallengeResult` provides `.retry`, `.retryWithDPoPNonce`, and
  `.unhandled`; `HTTPChallengeResult.init(shouldRetry:isDPoPNonceRetry:)` sets
  `isDPoPNonceRetry` to `false` when `shouldRetry` is `false`. The transport
  allows one `isDPoPNonceRetry` per request without counting it against
  `maximumAuthorizationAttempts`. `maximumAuthorizationAttempts` (renamed from
  `maxAuthorizationAttempts` on `HTTPClientAuthorizer` and
  `OAuthConfiguration.AuthorizationLimits`) counts total attempts for one request,
  including the initial attempt (`1` allows no non-nonce retry; the default `3`
  allows up to `2` retries).
- `didReceiveResponse(headers:for:)` is now `async` and receives the URL that
  answered, after any redirects (not the initial request URL).
- `validateEndpointSecurity(for:)` is removed from both `HTTPClientAuthorizer`
  and `OAuthAuthorizer`: `HTTPClientTransport` always checks that the endpoint
  (and the URL after `requestModifier`) is `https`, or `http` on a loopback
  host, without a fragment, before calling the authorizer.
- `OAuthScopeSelecting` now refines `Sendable`, because `OAuthAuthorizer` calls
  it from several tasks at once.
- `OAuthAccessToken` has a new stored property, `keyThumbprint`, with a
  defaulted initializer parameter; tokens saved by the previous release decode
  with `nil`.

### `OAuthTokenStorage`

`TokenStorage` and `InMemoryTokenStorage` are replaced by `OAuthTokenStorage`
(not class-bound, `: Sendable`) and `InMemoryOAuthTokenStorage`. Tokens are now
keyed by canonical resource `URL` (RFC 8707 §2) so one store can serve
authorizers for multiple servers, and every method is `async throws`: storage
errors fail the request with `MCPError.transportError(_:)`.

Before:

```swift
final class KeychainTokenStorage: TokenStorage {
    func save(_ token: OAuthAccessToken) { ... }
    func load() -> OAuthAccessToken? { ... }
    func clear() { ... }
}
```

After:

```swift
struct KeychainTokenStorage: OAuthTokenStorage {
    func save(_ token: OAuthAccessToken, for resource: URL) async throws { ... }
    func load(for resource: URL) async throws -> OAuthAccessToken? { ... }
    func clear(for resource: URL) async throws { ... }
}
```

Signed Apple apps can use `KeychainOAuthTokenStorage` with their own service identifier
in place of the custom implementation above.

The resource key can change once the authorizer reads the server's protected
resource metadata (for example, from `https://mcp.example.com/mcp` to
`https://mcp.example.com`). For a store that persists tokens across launches,
set `OAuthConfiguration.EndpointOverrides(resource:)` to the server's resource
so the first request after launch finds its token immediately.

### `HTTPClientTransport` `requestModifier`

`HTTPClientTransport.init`'s `requestModifier` changed from
`(URLRequest) -> URLRequest` to
`(@Sendable (inout URLRequest) async throws -> Void)?` (default `nil`). It
runs after the transport's headers and before the authorizer's headers and
`Mcp-Session-Id`. An error it throws fails the request with
`MCPError.transportError(_:)`, and its time does not count against
`Client.Configuration.discoveryTimeout`.

Before:

```swift
let transport = HTTPClientTransport(
    endpoint: endpoint,
    requestModifier: { request in
        var modified = request
        modified.setValue("value", forHTTPHeaderField: "X-Custom")
        return modified
    }
)
```

After:

```swift
let transport = HTTPClientTransport(
    endpoint: endpoint,
    requestModifier: { request in
        request.setValue("value", forHTTPHeaderField: "X-Custom")
    }
)
```

### `Transport` protocol

`Transport` is frozen for 1.0 with `TransportSendOptions`, `TransportWrapper`,
and seven defaulted protocol hooks replacing concrete transport downcasts in
`Client` and `Server`:

- `Transport.logger` is now `nonisolated`.
- `send(_ data: Data, options: TransportSendOptions) async throws` replaces
  `send(_ data: Data) async throws` as the protocol requirement. A default
  extension provides `send(_ data: Data)` forwarding with empty options, so
  call sites passing only `Data` still compile.
- `receive()` is now `async` (existing `await transport.receive()` calls still
  compile).
- Seven hooks with default implementations handle optional transport features:
  `didNegotiate(protocolVersion:)`, `abandonRequest(_:)`,
  `authorizationEnd(of:)`, `authorizationDuration(of:since:)`,
  `prepare(servingProtocolVersions:)`, `isSessionless`, and
  `httpRequest(for:)`. Wrap another transport with `TransportWrapper` to
  forward every hook automatically.
- `HTTPContextProviding` is removed: implement `Transport.httpRequest(for:)`
  directly. `httpRequestContext(for:)` is renamed to `httpRequest(for:)` on
  `StatefulHTTPServerTransport` and `StatelessHTTPServerTransport`.
- `HTTPClientTransport.updateNegotiatedProtocolVersion(_:)` is renamed to
  `didNegotiate(protocolVersion:)`.

Before:

```swift
actor CustomTransport: Transport, HTTPContextProviding {
    let logger: Logger
    func send(_ data: Data) async throws { ... }
    func receive() -> AsyncThrowingStream<Data, Swift.Error> { ... }
    func httpRequestContext(for id: ID) async -> HTTPRequest? { ... }
}
```

After:

```swift
actor CustomTransport: Transport {
    nonisolated let logger: Logger
    func send(_ data: Data, options: TransportSendOptions) async throws { ... }
    func receive() async -> AsyncThrowingStream<Data, Swift.Error> { ... }
    func httpRequest(for id: ID) async -> HTTPRequest? { ... }
}
```

### Async HTTP request validation

`HTTPRequestValidationPipeline` is removed, and HTTP request validation is now
asynchronous so token and request validators can perform async work (such as
JWKS fetches or remote introspection) without blocking threads:

- `StatefulHTTPServerTransport.init` and `StatelessHTTPServerTransport.init`
  take `validators: [any HTTPRequestValidator] = defaultValidators` instead of
  `validationPipeline:`.
- `HTTPRequestValidator.validate(_:context:)`,
  `BearerTokenValidator.TokenVerifier` (renamed from `TokenValidator`),
  `BearerTokenValidator.ChallengeScopeProvider`,
  `BearerTokenValidator.RequirementPredicate`, and
  `StandardValidationPipeline.validate(_:context:)` are now `async` (synchronous
  closures still convert automatically).
- Built-in SDK validators other than `BearerTokenValidator` (which awaits
  `requiresAuthentication`, `tokenVerifier` when Bearer credentials are present,
  and `challengeScopeProvider` when building a challenge response) continue to
  run inline without suspending on the transport actor; custom async validators
  suspend.

Before:

```swift
let transport = StatefulHTTPServerTransport(
    validationPipeline: StandardValidationPipeline(validators: [
        OriginValidator.localhost(),
        BearerTokenValidator(
            resourceMetadataURL: metadataURL,
            resourceIdentifier: resourceURL,
            tokenValidator: { token, _, _ in .valid(BearerTokenInfo()) }
        ),
    ])
)
// Or, for defaults:
let defaults = StatefulHTTPServerTransport(validationPipeline: nil)
```

After:

```swift
let transport = StatefulHTTPServerTransport(
    validators: [
        OriginValidator.localhost(),
        BearerTokenValidator(
            resourceMetadataURL: metadataURL,
            resourceIdentifier: resourceURL,
            tokenVerifier: { token, _, _ in .valid(BearerTokenInfo()) }
        ),
    ]
)
// Or, for defaults (omit `validators:` or pass `StatefulHTTPServerTransport.defaultValidators`):
let defaults = StatefulHTTPServerTransport()
```

### `NetworkTransport` and `MCPError.isResourceTemporarilyUnavailable`

- `NetworkTransport.Heartbeat`, `NetworkTransport.HeartbeatConfiguration`,
  `NetworkTransport.BufferConfiguration`, and
  `NetworkTransport.init(connection:logger:heartbeatConfig:reconnectionConfig:bufferConfig:)`
  are removed.
- Use `NetworkTransport.init(connection:maximumMessageLength:connectTimeout:reconnection:logger:)`:
  - `maximumMessageLength` defaults to 16 MiB (`Int.max` removes the limit).
  - `connectTimeout` defaults to `.seconds(30)` (must be positive) and caps
    both `connect()` and reconnections.
  - `reconnection` defaults to `.disabled` (reconnection was on by default in
    0.12.1). Pass `.enabled` (renamed from `.default`, with a fix-it tombstone)
    or `NetworkTransport.ReconnectionConfiguration(isEnabled:maximumAttempts:initialDelay:maximumDelay:multiplier:)`
    to opt back in. `maximumAttempts` now counts all dial attempts, including
    the first, rather than retries: pass the old `maxAttempts + 1` to retain
    the same budget (the new default is five total attempts). Each retry waits
    `initialDelay * multiplier^(n - 1)`, capped at `maximumDelay`, with defaults
    of 500 milliseconds, 1.5, and 30 seconds. `backoffDelay(forAttempt:)`
    returns `Duration`. Invalid configuration values clamp at construction
    and mutation.
  - `NetworkTransport` no longer sends heartbeats (it still skips heartbeats
    received from 0.12 peers).
- `MCPError.isResourceTemporarilyUnavailable(_:)` is removed: transports handle
  `EAGAIN` internally, and `Client` and `Server` no longer retry `receive()`
  after it.

`NetworkTransport.connect()` and `send(_:options:)` throw `MCPError.transportError`
wrapping the original `NWError`, instead of a raw `NWError` or an `internalError`
send-error string. `CancellationError` and existing `MCPError` values pass through
unchanged.

Before:

```swift
let transport = NetworkTransport(
    connection: connection,
    heartbeatConfig: .disabled,
    reconnectionConfig: .default,
    bufferConfig: .unlimited
)
```

After:

```swift
let transport = NetworkTransport(
    connection: connection,
    maximumMessageLength: .max,
    connectTimeout: .seconds(30),
    reconnection: .enabled
)
```

### `Server.waitUntilFinished()`

`Server.waitUntilCompleted()` is renamed to `waitUntilFinished()` (fix-it
tombstone) and is now `async throws`. Every call without `try` no longer
compiles: rename the call, add `try`, and handle or propagate the error.

Before:

```swift
try await server.start(transport: transport)
await server.waitUntilCompleted()
```

After:

```swift
try await server.start(transport: transport)
try await server.waitUntilFinished()
```

- It returns normally when the receive stream finishes (for example at the end
  of standard input), when the stream throws `MCPError.connectionClosed` (the
  peer closed the connection), or after `stop()` once the transport is
  disconnected.
- It throws any other error the receive stream throws (for example
  `MCPError.transportError` when a stdio read fails or a `NetworkTransport`
  loses its connection), and it throws `start()`'s error when called during or
  after a failed `start()`.
- As before, cancelling the calling task does not end the wait: call `stop()`
  from a cancellation handler, and the wait returns once `stop()` has
  disconnected the transport.
- `Server.start(transport:)` throws `MCPError.alreadyConnected` if called while
  the server is already starting or running (leaving the active run unaffected),
  or `MCPError.connectionClosed` if `stop()` is called while `connect()` is
  pending and `connect()` succeeds (ending the run normally once `stop()`
  disconnects).

### `Client.withBatch(isolation:body:)` and `Client.Batch`

`Client.withBatch(body:)` took an `@escaping @Sendable` closure returning
`Void`, which prevented mutating local variables or actor state in Swift 6, and
`Client.Batch` was an `actor` that kept registering unsent requests if it
escaped `withBatch`. It is now:

```swift
@discardableResult
public func withBatch<R: Sendable>(
    isolation: isolated (any Actor)? = #isolation,
    body: (Batch) async throws -> R
) async throws -> R
```

- Trailing-closure call sites compile unchanged, and a single-expression body
  ending in `batch.add(...)` needs no `_ =`.
- `body` inherits the caller's actor isolation and can return a value directly,
  so `nonisolated(unsafe)` workarounds and collector actors can be removed.
- `Client.Batch` is now a `Sendable` struct instead of an `actor`.
  `addRequest(_:)` is replaced by `add(_:)`, which returns a `RequestHandle`.
  Calling `add(_:)` after `withBatch` returns now throws
  `MCPError.requestFinished`.

### `Response.id`

`Response<M>.id` (and its `Identifiable.ID` associated type) changed from `ID`
to `ID?` so unattributed JSON-RPC error responses carrying `"id": null` are
represented as `nil` rather than colliding with the empty-string ID `""`.

- Unwrap `response.id` where a non-optional `ID` is expected.
- `Response(id:result:)` still requires a non-optional `ID` for success
  responses, while `Response(id:error:)` and
  `Response(id:result:)` (taking `Swift.Result`) accept `ID?`.

### Platforms

The minimum platforms are the releases of the macOS 15 year
([VERSIONING.md](../VERSIONING.md#platforms)):

| Platform | 0.12 | 1.0.0 |
|---|---|---|
| macOS | 13 | 15 |
| Mac Catalyst | 16 | 18 |
| iOS | 16 | 18 |
| tvOS | 16 | 18 |
| watchOS | 9 | 11 |
| visionOS | 1 | 2 |

A package or app that depends on `MCP` raises its own minimums (its
deployment targets) to at least these; SwiftPM and Xcode refuse to build a
target whose minimum is lower than that of a product it uses:

```swift
// Before
platforms: [.macOS(.v13), .iOS(.v16)],
// After
platforms: [.macOS("15.0"), .iOS("18.0")],
```

The string form works with every manifest tools version; the `.v15` and `.v18`
constants need `swift-tools-version: 6.0` or later.

An app that still supports macOS 13 or 14, or the matching iOS, Mac Catalyst,
tvOS, watchOS or visionOS releases, stays on 0.12:
`.upToNextMinor(from: "0.12.1")`. The Linux requirements are unchanged.
Nothing else changes with the minimums: the SDK uses no API that is new in
these releases.

## Behavior changes

### Omitted server capabilities are derived from handlers

Omitting `capabilities:` on `Server.init` (`capabilities: nil`) now derives
server capabilities automatically from every application handler registered
with `setHandler(for:_:)` (and merges SDK extensions such as `serveTasks`,
`serveSkills`, and `serveAppResources`), instead of leaving capabilities empty.
A server that registers no application handlers still advertises `{}`. Pass
explicit `capabilities: []` to disable automatic derivation from
`setHandler(for:_:)` (SDK extension installers such as `serveTasks`,
`serveSkills`, and `serveAppResources` still declare their own extension
capabilities).

For a server that omits `capabilities:` and registers `ListTools` and
`CallTool`, the wire `capabilities` object changes from empty to derived:

Before (0.12.1):

```json
{}
```

After (1.0.0):

```json
{"tools":{}}
```

### Saved configurations

`Server.Configuration` gained `protocolVersions`, `cacheHints`,
`defaultCacheHint`, `maximumSubscriptionStreams` and
`maximumSubscriptionsPerStream`; `Client.Configuration` gained `protocolMode`,
`logLevel`, `discoveryTimeout`, `multiRoundTrip`,
`maximumConcurrentServerRequests`, `tasks` and `maximumContextInclusion`. A
missing key decodes to the default of its initializer parameter, so JSON
encoded by the previous release, `{"strict":true}`, still decodes.
The `strict` JSON key remains unchanged for both client and server, even though
its Swift property is `isStrict`. No `max*` saved keys existed in 0.12.
Prerelease-only keys now use the full names `maximumConcurrentServerRequests`,
`maximumContextInclusion`, `maximumRounds`, `maximumInputRequests`,
`maximumSubscriptionStreams`, `maximumSubscriptionStreamsPerPrincipal`, and
`maximumSubscriptionsPerStream` (formerly `maxResourceSubscriptions`).
Counts below their smallest meaningful value and negative or non-finite millisecond
durations throw `DecodingError.dataCorrupted`; missing fields with defaults
use those defaults. `RequestTimeout.durationMs` has no default and remains
required, throwing `DecodingError.keyNotFound` when absent.
Subscription count limits and `maximumInputRequests` preserve zero as none allowed;
negative values clamp to zero when constructed or mutated and throw when decoded.
Attempt, enabled round, and concurrency counts require at least one.
`maximumSubscriptionsPerStream` separately caps resource URIs and task IDs.
`serveAppResources`, like `serveTasks` and `serveSkills`, must be called before
starting the server; all three advertise their extension even when automatic
capability derivation is disabled.

`Client.Configuration` and `Client.Configuration.TaskOptions` encode their
durations as whole-millisecond JSON keys (`discoveryTimeoutMs`,
`minimumPollIntervalMs`, `maximumPollIntervalMs`, `defaultPollIntervalMs` and
`requestedTimeToLiveMs`) instead of Swift `Duration`'s `[high, low]` attosecond
representation. `discoveryTimeoutMs: null` disables the timeout while an absent
key keeps the 10-second default. `TaskRecord` and `CacheHint` pin their
`CodingKeys` (`ttlMs`, `pollIntervalMs`), and task RFC 3339 timestamps
(`createdAt`, `lastUpdatedAt`) clamp store dates outside
`1970-01-01T00:00:00Z...9999-12-31T23:59:59Z` (and `NaN` to the epoch) so
encoded timestamps are always valid four-digit-year dates.

### Sampling handlers see `includeContext` capped at `none`

`Client.Configuration.maximumContextInclusion` defaults to `.none`. When a
server asks for `includeContext: thisServer` or `allServers`, the client lowers
it to the cap before the `withSamplingHandler` handler runs, so the handler
sees `.none`. This holds at both eras, for requests and input requests alike.
To keep the previous behavior, raise the cap:

```swift
let client = Client(
    info: Implementation(name: "App", version: "1.0"),
    configuration: [.maximumContextInclusion(.allServers)]
)
```

Both values are deprecated by the specification (SEP-2596), so the compiler
warns about them. `Sampling.ContextInclusion` is `Comparable`:
`none < thisServer < allServers`.

### Servers serve 2026-07-28

`Server.Configuration.protocolVersions` defaults to
`Version.stateless + Version.handshake`. A request whose `_meta` carries
`io.modelcontextprotocol/protocolVersion: "2026-07-28"` is served statelessly,
and `server/discover` and `subscriptions/listen` are answered by the server.
Requests without that key are served as before. To keep the previous behavior:

%include Examples/Snippets/Guides/Migration.swift migration-handshake-only

See [protocol_versions.md](protocol_versions.md) for what changes per request.

### Clients connect at 2026-07-28

`Client.Configuration.protocolMode` defaults to `.automatic`. `connect`
sends `server/discover` at 2026-07-28. When the server serves that revision,
the connection is stateless: every request carries `_meta`, there is no
session, and the server cannot send requests to the client; it returns
input-required results, which the client answers with the same handlers. When
the server does not serve it, or answers -32601 like a server that predates
`server/discover`, the client sends `initialize` as before. Some calls behave
differently on a stateless connection: `notifyRootsChanged()` does nothing,
`setLoggingLevel(_:)` sets the level of later requests, `ping()` sends
`server/discover`, and notifications arrive only on `subscriptions/listen`
streams. The full lists are in
[client.md](client.md#what-changes-at-2026-07-28) and
[protocol_versions.md](protocol_versions.md#stateless-connections). Code that
relies on the handshake behavior, such as `notifications/roots/list_changed`,
keeps the previous behavior with `.handshake`:

%include Examples/Snippets/Guides/Migration.swift migration-handshake-client

`Version.supported` now contains 2026-07-28. Code that used it as the list of
`initialize` revisions reads `Version.handshake`. `Version.latestHandshake` is
still 2025-11-25. `HTTPValidationContext` defaults `supportedProtocolVersions`
to `Version.handshake`, the revisions that sessions serve; a custom stateless
pipeline passes `Version.stateless + Version.handshake`.

Against a server that serves only the handshake, a default client sends one
extra request per connection: `server/discover`, answered with an error, then
`initialize`. A server that does not answer requests sent before
`initialize` delays each connection by up to
`Client.Configuration.discoveryTimeout` (10 seconds by default) before the
client sends `initialize`. Clients that open many short connections to such
servers, or that connect to a server that does not answer, use `.handshake`
or a shorter `discoveryTimeout`.

### `data:` URL strings

Because `Value.data` is removed (see [`Value.data`](#valuedata)),
the SDK no longer parses or rewrites `data:` URL strings automatically anywhere
— not in messages, tool arguments, `structuredContent`, `_meta`, or
`MCPError.data`. A `data:` URL string such as `data:,hi` arrives verbatim as
`Value.string` instead of being rewritten as `data:text/plain;base64,aGk=`.

### Handlers

- A request whose parameters do not decode fails with -32602
  `Invalid params for <method>: ...`. The previous release answered -32603.
- `tools/call`, `prompts/get` and `resources/read` handlers of `initialize`
  clients never see `inputResponses` or `requestState` sent by the client: the
  server removes them. Only the server's own round trips set them.
- `Server.HandlerContext.notify(_:)`, `reportProgress(_:total:message:)`,
  `log(level:logger:data:)`, and server-to-client requests on `context` pass
  the request's ID to the transport so `StatefulHTTPServerTransport` sends them
  on that request's SSE stream. Calling those operations after the handler
  returns throws `MCPError.requestFinished`, and after the request is cancelled
  throws `CancellationError`. Top-level `Server.notify`, `log`,
  `requestSampling`, `requestElicitation`, and `listRoots` send without a
  related request.
- `Server.AdmissionCheck` runs for `initialize` (including custom `Initialize`
  handlers), every 2026-07-28 request, every sessionless handshake request
  behind `StatelessHTTPServerTransport`, and any handshake request received
  before a session is initialized.
- Explicit `false` capability and protocol flags re-encode as absent (`{}`).
- A server whose `protocolVersions` lists no handshake revision answers
  `initialize`, and every request without a stateless `_meta`, with -32022.
  The previous release negotiated a handshake revision anyway.
- A strict (`isStrict`) server ignores notifications before `initialize`. The
  previous release answered them with an error response with a random id. A
  message the server cannot read, and an empty batch, are answered with
  `"id": null`.
- `Tool` leaves a `nil` description out of the JSON instead of writing
  `"description": null`.

### Client handlers and requests

- Handlers no longer run on the receive loop. Notification handlers run one
  at a time, in order, and may await requests on the same client. A response
  is delivered at once, after the queued progress notifications of its own
  request. Server-to-client requests at 2025-11-25 run concurrently, each in
  its own task, at most `Configuration.maximumConcurrentServerRequests` (4) at
  once, and `notifications/cancelled` from the server cancels the task; a
  cancelled handler counts against the limit until it returns. The previous
  release ran every handler on the receive loop, so a handler that awaited a
  request on the same client never returned.
- The client answers a server `ping` at once with an empty result, outside
  that limit. The previous release answered -32601. A `Ping` handler
  registered with `setHandler(for:_:)` still answers it instead.
- When the transport finishes its receive stream (a stdio server exits, for
  example), the client does what `disconnect()` does and fails every pending
  request, and a `connect(transport:)` in progress, with `connectionClosed`,
  or with the stream's error, wrapped in `transportError` unless it is an
  `MCPError`. The previous release kept reading the finished stream, so they
  waited forever.
- `connect(transport:)` on a connected client disconnects the previous
  transport first; its pending requests fail with `connectionClosed`. The
  previous release replaced the transport and left the old message loop
  running.
- When the server answers `initialize` with a protocol version that is not in
  `Version.handshake`, `connect(transport:)` disconnects and throws
  `internalError("Server's protocol version is not supported: <version>")`. The
  client does not send `notifications/initialized`. The previous release used
  the server's version.
- Cancelling the task that awaits `RequestHandle.value` cancels the request
  (unlike 0.12.1's passive `Task.value`). Every waiter then receives
  `CancellationError`. Use `Task { try await handle.value }.value` to wait
  without cancelling.
- A request is registered before `send(_:)` returns. `handle.cancel(reason:)`
  or `cancelRequest(_:reason:)` right after `send` always ends the request; a
  request cancelled before it was sent is not sent.
- `withBatch(isolation:body:)` requests get the 2026-07-28 `_meta` envelope,
  header parameters and the multi round-trip loop. On a stateless connection
  they are sent one by one. When the closure throws, its requests fail. When
  the connection closes or is replaced while the closure runs, the batch is not
  sent and `withBatch` throws `connectionClosed` (even if the closure returns
  normally).
- In strict mode (`Client.Configuration.isStrict`), `subscribeToResource(uri:)`
  (both revisions) and `unsubscribeFromResource(uri:)` (handshake revisions)
  now require the server to declare `resources.subscribe == true` and throw
  `MCPError.methodNotFound` (-32601) when `subscribe` is `false` or omitted.
  0.12.1 only checked that `resources.subscribe` was non-`nil`, so `false` was
  accepted.
- `Client.subscribedResourceURIs` now lists active handshake subscriptions
  (added when `resources/subscribe` succeeds, removed when
  `resources/unsubscribe` succeeds, and cleared on disconnect or reconnect) as
  well as 2026-07-28 listen-stream subscriptions. Internally subscriptions are
  tracked by exact Unicode scalars so canonically equivalent spellings stay
  independent; the returned `Set<String>` merges canonically equivalent
  spellings into one entry while both remain subscribed.
- `SubscribeToResource.Parameters` and `UnsubscribeFromResource.Parameters` now
  have public `init(uri:meta:)` initializers.
- `.stateless(version:)` no longer retries with another version on -32022:
  it connects at `version` or throws.

### Sampling with tools

The specification's rules for sampling with tools (SEP-1577) are checked:

- The client answers -32602, and the sampling handler does not run, when a
  request has `tools` or `toolChoice` and `capabilities` has no
  `sampling.tools`. The previous release called the handler.
- The client answers -32602 when the messages break the rules for tool uses
  and tool results: tool uses are in assistant messages and tool results in
  user messages, a message with tool results holds only tool results, each
  tool use has a result in the next message, which is a user message, and
  each tool result answers a tool use in the message before it.
  `Server.requestSampling` throws -32602 for such messages before it sends
  the request. The previous release sent them.
- `Server.requestSampling` throws -32601 when the request has `tools` or
  `toolChoice` and the client did not declare `sampling.tools`, also when the
  server is not strict. The previous release sent the request.

### HTTP server transports

Both server transports return header validation errors before malformed-body errors. On an
unsupported method, responder replies and authentication challenges take precedence over the
transport's 405. The stateful transport does not add `Mcp-Session-Id` to validator responses;
transport-owned errors echo it only when the request carried the same ID byte for byte.

`StatefulHTTPServerTransport`:

- An unsupported `MCP-Protocol-Version` header is answered with HTTP 400 and
  -32022, with `data.supported` and `data.requested`. The previous release
  sent -32600 `Bad Request: Unsupported protocol version`.
- A request whose header names a stateless revision is answered with HTTP 400
  and -32022, listing `Version.handshake`, with the request id.
- Error bodies include the error's `data`.
- After its session ends, the transport runs its validators, then answers a
  request without `Mcp-Session-Id` with 400 and a request with any session ID
  with 404, echoing the ID only when it is the ended session's. The previous
  release answered every request with 404, before validation. Route a new
  sessionless `initialize` to a new transport and `Server`.

`StatelessHTTPServerTransport` was rewritten:

- Notifications that a handler sends through its `HandlerContext` are no longer
  dropped. When the client accepts `text/event-stream`, the response is an SSE
  stream that carries them and ends with the response. On handshake requests
  this includes the list-changed and resource-updated notifications the handler
  sends.
- A handshake request other than `initialize` runs `Server`'s `admissionCheck`
  with `nil` client info and capabilities: without a session, nothing ties it
  to an earlier `initialize`. The previous release ran `initializeHook` for
  `initialize` only and served the requests that followed.
- A `notifications/cancelled` that the transport honors ends the cancelled
  request's HTTP response without a JSON-RPC response: 202 Accepted with no
  body, or the end of its SSE stream.
- At 2026-07-28, JSON-RPC errors use HTTP status codes: 404 for -32601; 400
  for -32600, -32602 and -32020 to -32022; 200 for other errors. On
  handshake requests, -32022 is 400 and other errors keep 200.
- The default validators accept 2026-07-28 in `MCP-Protocol-Version`. After
  validation, the transport requires `Mcp-Method` and `Mcp-Name` on 2026-07-28
  requests (-32020).
- Error bodies carry the error's `data`, and the request id when the body
  could be parsed.
- Each request gets an internal JSON-RPC id while it is in flight, so
  concurrent clients may reuse ids.
- When the transport stops before a response, the request gets HTTP 503
  instead of 500.
- One `Server` behind the transport answers every `initialize`. The previous
  release answered the first and sent -32600 to later clients.
- When the HTTP adapter cancels a request whose JSON response is pending (the
  client went away), the server's handler is cancelled, as for an SSE stream.

`StatefulHTTPServerTransport` keeps at most `eventStoreCapacity` events
(default 1000) and `eventStoreByteCapacity` bytes (default 16 MiB) per session
for `Last-Event-ID` replay. The previous release kept every event until the
session ended. Emitted event counters start at `1`, so a `Last-Event-ID` with
counter `0` is rejected with HTTP 400.

### Server default handlers

- `start(transport:)` keeps a handler you registered for `initialize`, `ping`,
  `server/discover` or `subscriptions/listen` before it. The previous release
  replaced it with the built-in one. An `initialize` handler of yours replaces
  the SDK's default version negotiation; when it returns a result on a stateful
  connection, the server records the client's info and capabilities, the
  returned `protocolVersion`, and marks the session initialized. Any
  `admissionCheck` passed to `Server.init` still runs before the handler.
- A server with the `logging` capability answers `logging/setLevel` itself on
  handshake connections and `log(level:logger:data:)` drops messages below the
  level. The previous release had no such handler (clients got -32601) and sent
  every message. A `SetLoggingLevel` handler of yours still replaces it.
- `Server.HandlerContext` has a public initializer, for tests.
- A stopped server is released. In the previous release the built-in handlers
  kept every started `Server` alive, so a server per session leaked one per
  session.

### Server-to-client request cancellation

- `Server.requestSampling`, both `requestElicitation` overloads, and
  `listRoots` (and their counterparts on `Server.HandlerContext`) now withdraw
  the outgoing request with `notifications/cancelled` and throw
  `CancellationError` when the task awaiting them is cancelled. The withdrawal
  waits for an in-flight request send to finish (skipping
  `notifications/cancelled` if the request send fails) and finishes sending
  before the awaiting handler resumes. If the client has already answered, the
  answer is returned and no `notifications/cancelled` is sent.
- Over HTTP, after the client cancels the parent request whose handler awaits
  one of these methods, the parent request's stream is already closed:
  `StatefulHTTPServerTransport` sends `notifications/cancelled` on the
  session's standalone GET stream (or stores it for replay when no GET stream
  is open), and `StatelessHTTPServerTransport` drops it cleanly. On stdio,
  `InMemoryTransport`, and `NetworkTransport`, the withdrawal arrives on the
  connection as usual.
- `Server.cancelRequest(_:reason:)` is removed (`@available(*, unavailable)`);
  cancel the task awaiting `requestSampling`, `requestElicitation`, or
  `listRoots` instead.

### Icon themes, response errors, and task equality

- `Icon.Theme` is an open `RawRepresentable` struct (`.light`, `.dark`) so
  unrecognized `theme` strings from newer revisions decode as themselves and
  round-trip losslessly instead of failing the enclosing listing. Add a
  `default` branch to any `switch` over `Icon.Theme`.
- `Response.id` is now `ID?` so JSON `"id": null` on unattributed error
  responses is represented as `nil` rather than colliding with the empty-string
  ID `""`. A response carrying `"id": null` with a `result` (rather than an
  `error`) is refused with `DecodingError.dataCorrupted`, and `ID.init(from:)`
  no longer decodes JSON `null` as `""`.
- `Response.init(from:)` re-decodes a present `result` or `error` member on
  failure so `DecodingError` reports the failing coding path (such as
  `result.tools[0].name`) instead of a generic root `"Invalid response"` error.
- `TaskSnapshot` equality and hashing ignore its internal wire-generation
  field, so a task decoded from 2025-11-25 compares equal to the same task
  constructed with `init`.

### HTTP client transport

- A non-2xx response with a JSON-RPC error body for the request (same ID) is
  delivered as the error of that request. The previous release threw
  `internalError("Bad request")` and similar, which hid the server's code and
  message. Any other body still gives the status error.
- The `MCP-Protocol-Version` header comes from the message's `_meta` when it
  has one.
- The default `configuration` is `HTTPClientTransport.defaultConfiguration`:
  `httpMaximumConnectionsPerHost` is 64 instead of the system's 6. The old
  limit deadlocked five or more concurrent calls that each waited for a
  server-to-client request. A configuration you pass is used as is; raise its
  limit the same way. The default configuration also turns the URL cache off
  (`urlCache` is `nil`), so JSON-RPC traffic does no on-disk cache I/O.
- A POST response stream that ends before its response is resumed with a GET
  carrying that stream's `Last-Event-ID`. When it cannot be resumed, the
  request fails with -32603. The previous release restarted the GET session
  stream with the last event ID of any stream, and a request whose stream the
  server could not replay waited forever.
- On Linux the transport reads responses as they arrive and handles SSE, as on
  Apple platforms. The previous release read each response only once the
  server ended it, dropped SSE bodies and opened no GET stream, so streamed
  results, server-to-client requests and notifications did not arrive.
- An SSE line, the data of one event, or a successful `application/json` response body
  longer than `maximumMessageLength` (16 MiB by default) fails the request with
  `internalError`. Pass a larger positive limit or `Int.max` for no limit. An event that the
  body ends before its closing blank line is discarded.
- A 404 to the GET stream of a session stops the stream, which is not
  reopened; the previous release kept reopening it with the expired session
  ID. The session ID is kept, so the next request carries it, receives the
  server's 404 and reports `isSessionExpired` to its caller.
- A transport dropped without `disconnect()` is released, and then stops its
  GET stream. The previous release never released it and, with
  `opensStandaloneStream: true`, kept reconnecting the GET stream.
- `connect()` after `disconnect()` throws `MCPError.connectionClosed` (and a
  second `connect()` throws `MCPError.alreadyConnected`): create a new
  transport to reconnect. The previous release raised an exception at the next
  send on Apple platforms. `disconnect()` also ends a notification's POST still
  waiting for its response.
- `Mcp-Session-Id` on a reply to a 2026-07-28 request, or on a transport
  configured for 2026-07-28, is ignored and does not open a standalone GET
  stream. When a transport configured for 2026-07-28 falls back to `initialize`
  against a handshake-only server, it still records `Mcp-Session-Id` from the
  `initialize` reply and opens the GET stream once `didNegotiate` switches to
  the handshake revision and `notifications/initialized` completes.
- `HTTPClientAuthorizer.didReceiveResponse(headers:for:)` receives the URL that
  actually answered the request (after redirects), not the initial request URL.
- Redirect handling:
  - `Authorization`, `Proxy-Authorization`, `Cookie`, and `Mcp-Session-Id` are
    sent only on same-origin redirects and stripped once a redirect goes to
    another origin (and stay stripped on any later hop, including a chain back
    to the initial origin). Credentials in
    `URLSessionConfiguration.httpAdditionalHeaders` are separated by
    `HTTPClientTransport.init` so they apply only to same-origin MCP requests
    and never reach cross-origin redirects or the authorizer's own token,
    discovery, or registration requests; `ServerCard.fetch` and OAuth
    discovery/token requests apply the same separation.
  - With an authorizer, each same-origin redirect calls
    `authorizationHeaders(for:method:)` again for the target URL and method (so
    DPoP proofs are freshly signed for the new hop and no stale `Authorization`
    header is carried when the authorizer returns empty); `DPoP` headers are
    stripped when not re-signed.
  - Redirects to non-HTTP(S) schemes, `https` to `http` downgrades, and hops
    crossing between remote and loopback or unspecified hosts (such as
    `localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, `0.0.0.0`, `::`, and
    IPv4-mapped/translated forms) are refused. Non-loopback private network
    addresses (RFC 1918) remain allowed for MCP requests.
  - A `401` or `403` after a cross-origin redirect (which carried no
    credentials, including chains that return to the original origin) fails
    immediately with `OAuthAuthorizationError.protectedResourceMismatch`
    without calling `handleChallenge(_:session:)`.
  - A `404` from a redirected hop that did not carry `Mcp-Session-Id` does not
    mark a live session expired (`HTTPStatusError.isSessionExpired` is `true`
    only when `Mcp-Session-Id` was sent on that hop).
  - On Linux, `HTTPClientTransport` follows up to 20 redirects itself,
    preserving request bodies on 307 and 308 redirects and stripping
    representation headers (`Content-Type`, `Content-Length`,
    `Content-Encoding`, `Content-Language`, `Content-Location`) and `Host` when
    301, 302, or 303 rewrite a request to `GET`.

### Stdio, network, and in-memory transports

- A received message longer than `maximumMessageLength` (16 MiB by default)
  ends the receive stream of `StdioTransport` and
  `NetworkTransport` with `internalError`. That closes the connection: a
  `Client` fails its pending requests with the error, and `NetworkTransport`
  cancels its `NWConnection`. The previous release buffered the message however
  long it grew. Pass `maximumMessageLength:` to raise the limit on
  `NetworkTransport`, `StdioTransport`, or `HTTPClientTransport`
  (`Int.max` removes it).
- `StdioTransport` no longer changes `O_NONBLOCK` on its descriptors and uses
  dispatch-source readiness instead of polling. Read errors (such as `EIO` or
  `ECONNRESET`) finish its receive stream with `MCPError.transportError`
  instead of ending the stream like end of input.
- `NetworkTransport` reconnection is off by default; `connectTimeout`
  (30 seconds by default) bounds `connect()` and reconnects, and `.waiting`
  states do not consume retry attempts. A graceful peer close (final content
  context) finishes the stream with `MCPError.connectionClosed`, while a
  non-final completed context (such as a UDP datagram or WebSocket message)
  keeps the stream open. With reconnection off, a lost connection finishes the
  stream with `MCPError.transportError` carrying the `NWError`; a failed send
  does not trigger reconnection.
- Every SDK transport (`HTTPClientTransport`, `StdioTransport`,
  `NetworkTransport`, and `InMemoryTransport`) serves a single connection:
  `connect()` throws `MCPError.alreadyConnected` when already connected and
  `MCPError.connectionClosed` after `disconnect()` (create a new transport to
  reconnect); `send(_:options:)` throws `MCPError.notConnected` before
  `connect()` and `MCPError.connectionClosed` after `disconnect()` or peer
  close. Disconnected `InMemoryTransport` pairs clear their peer reference so
  both actors deallocate.

### Exact code-point matching and 32-bit safety

- JSON-RPC `ID`, `ProgressToken`, task IDs and owners, method names, SEP-2243
  `Mcp-Method`/`Mcp-Name`/`Mcp-Param-*` headers and schema argument keys,
  resource subscription URIs, and `RequestState` audiences now compare by exact
  Unicode scalars rather than Swift canonical `String` equivalence. Canonically
  equivalent spellings (such as `"K"` vs `"\u{212A}"`, or NFC vs NFD forms) no
  longer match each other, and a `tools/call` argument key that matches a
  header-annotated schema property only by canonical equivalence is rejected
  with -32020.
- Wire-controlled integers that exceed `Int` bounds on 32-bit platforms
  saturate instead of trapping.

### Authorization

`OAuthAuthorizer` and its helpers:

- use authorization server metadata only when its `issuer` matches the
  candidate the metadata URL was built from (RFC 8414 §3.3). The previous
  release fell back to metadata with another issuer; now discovery fails with
  `OAuthAuthorizationError.authorizationServerIssuerMismatch`. The comparison
  is case-sensitive, and a root issuer may differ by a trailing slash only. To
  keep using a server whose metadata names its issuer differently, set it in
  `endpointOverrides.authorizationServer`, which is trusted;
- check the `iss` parameter of the authorization response against the issuer
  (RFC 9207);
- send `application_type` in dynamic client registration (SEP-837):
  `OAuthConfiguration.applicationType`, or inferred from the grant type and the
  redirect URI;
- refresh a rejected token at its own server first, read the protected
  resource metadata again when that does not help, and register again when
  the resource names another authorization server (SEP-2352);
- refresh a token only at the server that issued it;
- include the tool name in `HTTPAuthorizationChallenge.operationKey` for
  `tools/call` (for example `"tools/call fetch"`), so scope step-up tracking
  distinguishes different tools;
- fall back to `/authorize`, `/token` and `/register` at the server's origin
  only when a 2025-03-26 server answers 404 or 410 for every metadata URL;
  the previous release also did so after network errors and 5xx;
- keep the stored tokens and fail the challenge with the error when the
  metadata needed to refresh a rejected token cannot be read (a network
  error, an unexpected status) or the read is cancelled, instead of clearing
  them and starting a new authorization;
- renew a token proactively (`proactiveRefreshWindow`) at most once per token:
  when the renewal fails, the next 401 recovers. A token issued for less than
  the window is renewed halfway between its issue and 30 seconds before its
  expiry. The previous release refreshed before every request while the token
  was within the window, also after a failure;
- handle concurrent challenges one at a time. `InMemoryOAuthTokenStorage`
  (replacing `InMemoryTokenStorage`) is thread-safe and keyed per resource;
  custom `OAuthTokenStorage` implementations are called from several tasks. A
  challenge that waited for one that failed and left no usable token fails with
  the same error instead of running the flow again (one prompt for a cancelled
  authorization), and a waiting request can be cancelled;
- register again on the next flow when dynamic client registration throws.
  The previous release did not try again until the authorizer was recreated;
- distinguish pre-registered public clients
  (`TokenEndpointAuthentication.publicClient(clientID:)`) from dynamic
  registration (`.dynamicRegistration`) and Client ID Metadata Documents
  (`.clientIDMetadataDocument(_:)`);
- check the registration endpoint for private addresses, follow discovery
  redirects only to `https` hosts that are not private addresses, and to a
  loopback host only from a loopback host, and follow no redirect for token and
  registration requests;
- accept a loopback host (`localhost`, a name under `.localhost`,
  `127.0.0.0/8`, `::1`) in a URL a server names only when that server is on
  one: the challenge's `resource_metadata` URL and the listed authorization
  servers follow the MCP endpoint, and the authorization, token and
  registration endpoints follow the selected authorization server. The
  previous release accepted them from any server; now they fail with
  `privateIPAddressBlocked` before any request. To use a local authorization
  server with a remote MCP endpoint, set
  `endpointOverrides.authorizationServer` (and `tokenEndpoint` if needed),
  which may be on loopback;
- check the token endpoint that
  `OAuthTokenExchange.discoverTokenEndpoint(forIssuer:session:)` returns as
  `exchange` does. It throws `insecureAuthorizationServerEndpoint` when the
  endpoint is not `https`, `invalidResourceURI` when it has a fragment or no
  host, and `privateIPAddressBlocked` when its host is a private IP literal, or
  a loopback host while the issuer is not. The previous release returned it
  unchecked;
- count as private the IPv6 addresses that embed a private IPv4 address as
  IPv4-translated (`::ffff:0:0:0/96`) or 6to4 (`2002::/16`), and the
  local-use NAT64 prefix `64:ff9b:1::/48`. A host with `:` that is not an
  IPv6 address (`fc00::1::2`), an embedded IPv4 address that is not a
  canonical dotted quad (`[::ffff:012.0.0.1]`), brackets around anything but
  an IPv6 address (`[127.0.0.1]`) and a numeric host with a trailing dot
  (`10.0.0.1.`) are refused instead of passing as host names;
- accept `http://[::1]` as a loopback URL, as `http://127.0.0.1`, for the MCP
  endpoint, the redirect URI and redirect targets. The previous release
  refused it;
- no longer block host names that begin with `fc`, `fd` or `fe8` through
  `fe8b`: only IP literals are checked;
- compute PKCE challenges and sign `private_key_jwt` assertions with
  `swift-crypto`, so they work on Linux. `pkceS256Unavailable` is removed;
- read a `DPoP` challenge (RFC 9449) for `resource_metadata`, `scope` and
  `error` when the response has no `Bearer` challenge;
- canonicalize resource URIs per RFC 3986 §6 (lowercase scheme and host, no
  userinfo, default port, query, fragment, dot segments, or trailing slash,
  uppercase percent-encoding, and rejecting hostless URLs such as `https:///`),
  including `endpointOverrides.resource`. For a server where a trailing slash
  is significant, pass a custom `OAuthMetadataDiscovering` wrapper around
  `DefaultOAuthMetadataDiscovery` to `OAuthAuthorizer`. When discovery changes
  the resource key, a token reloaded under the new key is used only if issued
  by an authorization server listed in the protected resource metadata, bound
  to the configured DPoP signing key (when DPoP-bound), and DPoP-bound when
  the resource metadata sets `dpop_bound_access_tokens_required` (including
  raising `dpopRequired` when DPoP is not configured);
- normalize DPoP nonce storage keys by origin (ASCII-lowercased `encodedHost`
  with default ports `443` and `80` omitted);
- compute `private_key_jwt` `iat` and `exp` claims as `Int64` `NumericDate`s
  (safe past 2038 on 32-bit platforms) with a positive `Duration` lifetime,
  rejecting dates or expirations that overflow `Int64`.

### Package

The package requires Swift 6.2.3 tools (Xcode 26.2 or later):
`Package@swift-6.0.swift` is removed.

The `MCP` target depends on swift-crypto (`4.0.0..<6.0.0`). It seals
`requestState` with AES-GCM, computes PKCE challenges and signs
`private_key_jwt` assertions. It depends on Yams (`from: "6.0.0"`), which
parses the YAML frontmatter of skills. It no longer depends on eventsource:
`HTTPClientTransport` parses server-sent events itself. Code that imported
`EventSource` through the SDK declares the dependency itself.

The manifest requires swift-docc-plugin `from: "1.4.0"` instead of its `main`
branch. SwiftPM refuses a version-based requirement on a package whose
manifest has a branch-based dependency, so a package that depends on a
released `MCP` version now resolves.

### Fixes on `main` after 0.12.1

These commits on `main` (`a0ae212..234e412`) are part of 1.0.0:

- The `data:` URL parsing fixes from #309 and #310 are superseded by removing
  `Value.data` and the `Data` RFC 2397 helpers in 1.0.0; `Value` keeps every
  string verbatim as `.string`.
- `client_secret_basic` percent-encodes the client ID and secret
  (`application/x-www-form-urlencoded`, RFC 6749 §2.3.1) before the Base64
  step; the previous release sent them verbatim, so a credential with `:`,
  `@`, `%`, `+` or non-ASCII characters could reach the server altered
  (#300).
- Every character of a PKCE code verifier is equally likely; the first
  character of the alphabet was slightly more likely (#303).
- The default `authorizationRedirectURI`, a random loopback port, documented
  that the port was not bound until the callback server started (#302); 1.0.0
  removes the default and requires an explicit `redirectURI` on
  `OAuthConfiguration.authorizationCode(authentication:redirectURI:delegate:)`.
- `WWW-Authenticate` header parsing unescapes every quoted pair in a quoted
  parameter value (`\X` is `X`, RFC 7230 §3.2.6); the previous release
  unescaped only `\"`, so `\\` stayed two characters (#305).
- `NetworkTransport` with reconnection disabled cancels its `NWConnection`
  when the receive loop ends with an error. The previous release did not,
  so a connection the peer closed kept its socket in `CLOSE_WAIT` until the
  process exited. After five consecutive empty reads on a connection
  that is no longer ready, the receive stream finishes with
  `connectionClosed` and the connection is cancelled, where the receive loop
  ended and `receive()` kept waiting (#283). Heartbeats are no longer sent in
  1.0.0 (#326).
- `NetworkTransport` clears the connection's state update handler on the
  actor's executor when a connection attempt ends. The previous release also
  cleared it from the state stream's termination callback, on any thread, a
  data race (#301).
- `NetworkTransport.connect()` retries (when reconnection is enabled) by
  dialing a fresh connection to the same endpoint instead of restarting the
  cancelled `NWConnection`, which the platform does not allow, so a retry now
  completes. `connect()` no longer blocks indefinitely on an unreachable peer:
  `connectTimeout` (30 seconds by default) bounds the dial while `.waiting`
  states wait without consuming retry attempts. `disconnect()` stops a
  `connect()` in progress, and `connect()` after `disconnect()` throws
  `connectionClosed` (create a new transport to reconnect). A second `connect()`
  while one is in progress throws `alreadyConnected` instead of replacing the
  first one's connection. A retry dials `connection.endpoint`, so it is for
  outbound (client) connections; a connection accepted from an `NWListener`
  cannot be rebuilt this way.
- `StdioTransport.disconnect()` waits for the read loop and the sends in
  progress, then finishes the receive stream; in 1.0.0, `StdioTransport` never
  changes `O_NONBLOCK` on its descriptors (#297). A send in progress throws
  `connectionClosed` once `disconnect()` is called, and `connect()` after
  `disconnect()` throws `connectionClosed`.

Three commits add API, listed in [New opt-in features](#new-opt-in-features):
`Implementation` carries `description`, `websiteURL` and `icons` (#258),
`Value.numberValue` (#226), and `Value.init(encoding:)` takes any `Encodable`
instead of `Codable` (#227).

The other commits change no behavior: notification handlers are appended in
place (#118), the client calls `send(request).value` instead of an internal
helper (#304), the server reuses one encoder and decoder (#299), a
`NetworkTransport` test checks the transport instead of its mock (#311), the
conformance server spaces its progress notifications 50 ms apart instead of
50 µs (#329), `Package.resolved` pins swift-nio 2.100.0, which only the
conformance server and the HTTP server example use (#325), and the README,
agent guidance, CI and CODEOWNERS changed (#155, #294, #306, #308, #318, #320,
#331, #333).

## New opt-in features

| Feature | API | Guide |
|---|---|---|
| Choose the protocol era | `Client.Configuration.protocolMode`: `.automatic` (default), `.handshake`, `.stateless(version:)` | [protocol_versions.md](protocol_versions.md#protocol-modes) |
| Connection state | `Client.connectionInfo`, `Client.isConnected`, `Client.waitUntilDisconnected()` | [client.md](client.md#connection-state) |
| Per-request log level | `Client.Configuration.logLevel`, `Client.logLevel` | [client.md](client.md#logging) |
| Version model | `Version.handshake`, `Version.stateless`, `Version.profile(for:)`, `ProtocolProfile` | [protocol_versions.md](protocol_versions.md#version-lists) |
| Request context | `Server.HandlerContext` (`requestID`, `method`, `meta`, `httpRequest`, `protocolVersion`, `clientCapabilities`, `clientInfo`, `logLevel`, `isStateless`, `profile`, request-scoped operations), `Client.HandlerContext` | [server.md](server.md#handler-context) |
| Request handles & progress | `RequestHandle` (`id`, `progress`, `cancel(reason:)`, `value`), `NotificationHandlerRegistration.remove()` | [client.md](client.md#notifications-and-subscriptions) |
| Request and notification `_meta` | `Request.meta`, `Message.meta`, `MetaKey`, `Metadata` subscript & dictionary literal, `Metadata.protocolVersion` and accessors, `ProgressToken` literals | [protocol.md](protocol.md#per-request-_meta-keys) |
| Discovery | `DiscoverServer` | [protocol.md](protocol.md#discovery-and-protocol-modes) |
| Notification streams | `Client.listen(for:)`, `Client.Subscription` (`waitUntilFinished()`), `unsubscribeFromResource(uri:)`, `subscribedResourceURIs`, `Server.closeSubscriptions()`, `SubscriptionFilter` | [client.md](client.md#notifications-and-subscriptions) |
| Multi round-trip requests | `.inputRequired(_:meta:)`, `InputRequirement`, `InputRequest`, `InputResponse`, `Client.Configuration.multiRoundTrip` | [server.md](server.md#multi-round-trip-requests) |
| Server Cards (SEP-2127) | `ServerCard`, `ServerCardResponder`, `ServerCard.fetch(from:ifNoneMatch:session:)` | [server.md](server.md#server-cards), [client.md](client.md#server-cards) |
| MCP Apps (SEP-1865) | `Server.serveAppResources(_:listsInResources:)`, `UIResource`, `UIResourceMetadata`, `UIToolMetadata`, `Tool.ui`, `Client.Capabilities.ui`, `Client.readAppResource(uri:listing:)` | [server.md](server.md#mcp-apps), [client.md](client.md#mcp-apps) |
| Sampling with tools (SEP-1577) | `Server.requestSampling(...tools:toolChoice:...)`, `.sampling(_:)` input requests with `tools`, `Client.Configuration.maximumContextInclusion` | [server.md](server.md#sampling-with-tools), [client.md](client.md#sampling) |
| Skills (SEP-2640) | `Server.serveSkills(from:listsInResources:)`, `SkillCatalog`, `SkillPackage`, `InMemorySkillCatalog` (`replaceSkills(with:)`), `Client.listSkills(cursor:)`, `getSkill(uri:)`, `loadSkill(_:options:)`, `LoadedSkill` (`read(path:)`, `contents(ofDirectory:)`) | [server.md](server.md#skills), [client.md](client.md#skills) |
| Tasks (SEP-1686, SEP-2663) | `Server.serveTasks(with:)`, `TaskManager`, `TaskStore` (pagination & conditional update), `Server.HandlerContext.runAsTask(timeToLive:pollInterval:_:)`, `TaskContext`, `Tool.Execution`, `Client.Configuration.tasks`, `Client.taskHandle(for:)`, `TaskHandle`, `TaskSnapshot`, `SubscriptionFilter.taskIDs` | [server.md](server.md#tasks), [client.md](client.md#tasks) |
| Error codes | `MCPError.Code` (`Comparable`), `MCPError.code`, `ResultDecodingError` | [`MCPError.code`](#mcperrorcode) |
| Sealed request state | `Server.init(info:...requestStateProtection:)`, `RequestStateProtection`, `PrincipalResolver`, `AESGCMRequestStateCodec`, `RequestStateCodec` | [server.md](server.md#protecting-requeststate) |
| Cache hints | `CacheableResult`, `timeToLive`, `cacheScope`, `CacheHint`, `Server.Configuration.cacheHints` | [server.md](server.md#cacheable-results) |
| Result type | `ResultType`, `resultType` on the three input-capable results | [server.md](server.md#multi-round-trip-requests) |
| Request headers (SEP-2243) | `HTTPHeaderName` (`mcpMethod`, `mcpName`, `mcpParameterPrefix`), `Tool.HeaderParameter`, `Tool.headerParameters()`, `TransportSendOptions.headers`, `Transport.send(_:options:)` | [protocol.md](protocol.md#request-headers-sep-2243), [custom transports](protocol.md#custom-transports) |
| HTTP server transport & routing | `HTTPServerTransport`, `HTTPResponse`, `HTTPRequest.statelessProtocolVersion`, `HTTPRequest.values(forHeader:)` | [protocol.md](protocol.md#routing-both-eras-on-one-endpoint) |
| Per-request transport streams | `TransportSendOptions.relatedRequestID`, `Transport.send(_:options:)` | [protocol.md](protocol.md#custom-transports) |
| Wrapping transports | `TransportWrapper` | [custom transports](protocol.md#custom-transports) |
| Async HTTP validators | `StatefulHTTPServerTransport(validators:)`, `StatelessHTTPServerTransport(validators:)`, `defaultValidators`, `ProtectedResourceMetadataResponder` | [protocol.md](protocol.md#transports) |
| Gate incoming requests | `Server.init(info:...admissionCheck:)`, `Server.AdmissionCheck` | [server.md](server.md#the-admission-check) |
| Capability extensions | `extensions` on both capability structs | [server.md](server.md#capabilities-and-extensions) |
| Log level order | `LogLevel: Comparable` | [server.md](server.md#logging) |
| OAuth | `OAuthConfiguration` grant factories, `OAuthConfiguration.ApplicationType`, `HTTPAuthorizationChallenge.bearerChallenge`/`.dpopChallenge`, `OAuthProtectedResourceMetadata` | [protocol.md](protocol.md#authorization) |
| Enterprise-managed authorization, workload identity | `OAuthConfiguration.enterpriseManaged(...idTokenProvider:)`, `GrantType.jwtBearer`, `assertionProvider`, `OAuthTokenExchange` | [protocol.md](protocol.md#enterprise-managed-authorization) |
| DPoP-bound tokens | `OAuthConfiguration.dpop`, `OAuthConfiguration.DPoP` (`.ephemeral()`), `OAuthSigningKey`, `OAuthAccessToken.keyThumbprint`, `HTTPHeaderName.dpop`, `HTTPClientAuthorizer.didReceiveResponse(headers:for:)` | [protocol.md](protocol.md#dpop) |
| Replay store size | `StatefulHTTPServerTransport(eventStoreCapacity:)` | [protocol.md](protocol.md#transports) |
| Server metadata | `Server.init(info: Implementation(name:version:title:description:websiteURL:icons:), ...)`: sent in the `initialize` result and, at 2026-07-28, in `_meta["io.modelcontextprotocol/serverInfo"]` of every result, with `data:` icon URLs as written | [server.md](server.md#creating-a-server) |
| `Value` | `Value.numberValue` (`.int` or `.double` as `Double`); `Value.init(encoding:)` takes any `Encodable`, not only `Codable` | [server.md](server.md#calling-tools) |
