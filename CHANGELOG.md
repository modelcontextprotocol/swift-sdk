# Changelog

Release notes, newest first. Each release lists breaking changes, features, fixes, dependency
changes and deprecations ([VERSIONING.md](VERSIONING.md#release-notes)).

## Unreleased (1.1.0)

### Features

- Added redacted `CustomReflectable` conformances to `MCPError` and `HTTPStatusError`, redacted
  `CustomDebugStringConvertible` and `CustomReflectable` conformances to `ResultDecodingError` and
  `OAuthAuthorizationError`, and redacted `CustomStringConvertible`, `CustomDebugStringConvertible`,
  and `CustomReflectable` conformances to `OAuthAccessToken`, `OAuthChallenge`,
  `OAuthConfiguration`, `OAuthConfiguration.EndpointOverrides`,
  `OAuthConfiguration.TokenEndpointAuthentication`, `OAuthConfiguration.DPoP`,
  `OAuthConfiguration.EnterpriseIdentityProvider`,
  `OAuthConfiguration.EnterpriseIdentityProvider.Endpoint`, `OAuthTokenExchange.Request`,
  `OAuthTokenExchange.Response`, `HTTPRequest`, `HTTPResponse`, and `HTTPValidationContext`.

### Fixes

- `StatefulHTTPServerTransport` and sessionless `Server.HandlerContext` use the same normalized
  `MCP-Protocol-Version` as validation, so HTTP space/tab padding does not change SSE priming
  or the handler's protocol revision.
- `StdioTransport` logs the count of bytes discarded after the last newline at EOF, without
  logging their content or changing the normal stream completion behavior.
- `StatelessHTTPServerTransport` and `Server` reject unencoded `Mcp-Name` and recognized
  `Mcp-Param-*` values containing non-ASCII or control characters (including interior tabs).
  `Mcp-Method` validation and `HTTPRequest.statelessProtocolVersion` use the same printable-ASCII
  check. Surrounding HTTP spaces and tabs and correctly Base64-encoded names and parameters remain supported.
  `ProtocolVersionValidator` now also accepts surrounding HTTP spaces and tabs in `MCP-Protocol-Version`,
  including on `StatefulHTTPServerTransport`.
- `Client` bounds its general and progress inbound notification queues to 1,024 entries and 16 MiB
  of queued wire bytes each (retaining raw wire bytes while backed up, allowing a single oversized
  notification on an empty queue, dropping newest notifications on overflow with one initial
  warning per burst and a summary when the queue drains or disconnects). `StatefulHTTPServerTransport`
  and `StatelessHTTPServerTransport` bound live SSE streams to 16 MiB of buffered events (preserving
  server-to-client requests and terminal responses), and `HTTPClientTransport` applies
  response-header-driven byte caps on Linux.
- `HTTPClientTransport` now fails JSON-RPC requests immediately (synthesizing `-32603`) when the
  server answers with HTTP `202 Accepted` or an unexpected `Content-Type`, instead of logging and
  waiting until `requestTimeout`.
- `HTTPClientTransport` now rejects non-`text/event-stream` `Content-Type` headers on HTTP 200 GET
  SSE streams (while still allowing omitted `Content-Type`) and ignores `Content-Type` on HTTP 202
  responses when routing POST replies.
- `StatelessHTTPServerTransport.send(_:options:)` now throws `MCPError.internalError(_:)` when
  sending a server-to-client request to a client that did not accept `text/event-stream`, or when
  pending server-to-client requests fill the exchange's SSE output buffer (1,024 messages or 16 MiB).
- Tool calls over HTTP no longer fail with `NSURLErrorTimedOut` when the server is silent for 60
  seconds. `HTTPClientTransport.defaultConfiguration.timeoutIntervalForRequest` is now 3,600 seconds
  (was 60), so a request on a connection that dies silently can wait up to an hour. To end it
  sooner, set `connectTimeout` and `requestTimeout`. As before, `requestTimeout` does not cover
  `send(_:)`, `withBatch(isolation:body:)` or `waitForTaskResult(id:)`: use `value(timeout:)` on a
  request handle, or cancel the awaiting task. Requests that a custom `HTTPClientAuthorizer` sends
  on the session it gets can wait that long too, and `requestTimeout` does not count that time.
  Notifications and responses still time out after 60 seconds. A `URLSessionConfiguration` with
  any other value works as before.
- Batched `subscriptions/listen` requests on `Server` are now rejected with `-32600`
  (`invalidRequest`) instead of opening a streaming subscription inside a JSON-RPC batch and
  hanging sibling items in the batch.
- Hardened logging, error formatting, and peer-string sanitization (#460):
  - Omitted raw `Mcp-Session-Id` values, `Last-Event-ID` / SSE event ID values, null-ID response
    payloads, and malformed incoming frame bytes from client, server, and HTTP transport logs, and
    sanitized peer-controlled identifiers, methods, header names, content types, SSE event types,
    and cancellation reasons.
  - **Wire-visible and error-text changes**: `MCPError.transportError` (`-32001`) JSON-RPC
    `message` and `data.error` (as well as failed task `statusMessage` recorded by `TaskManager`)
    now emit redacted error summaries instead of raw `localizedDescription` — omitting failing
    `URLError` URLs on the wire and reporting only the Swift type name for unrecognized custom
    `Error` types. `MCPError.resourceNotFound` now redacts URIs in `errorDescription`,
    `description`, `debugDescription`, and `customMirror` while keeping JSON-RPC wire `message` and
    `data.uri` unchanged. `OAuthAuthorizationError` for `.authorizationResponseStateMismatch` now
    leaves `expected` and `actual` empty so raw CSRF state nonces are not stored or logged.
- Resource templates added with `Server.addResourceTemplate(_:handler:)` now match URIs in which the
  template's literal text is percent-encoded, as RFC 6570 expansion does for non-ASCII characters and
  spaces. `docs://ガイド/{page}` matches `docs://%E3%82%AC%E3%82%A4%E3%83%89/intro` instead of failing
  with `MCPError.resourceNotFound(uri:message:)`. If a broader template such as `docs://{+rest}` is
  also registered, it used to answer that URI; now the more specific template does. Static resources
  added with `Server.addResource(_:handler:)` match the percent-encoded form of their URI too, so they
  still take precedence over templates.

## 1.0.0

The first release with the 1.x stability promise ([VERSIONING.md](VERSIONING.md)). It adds the
2026-07-28 revision of MCP next to the `initialize`-based revisions (2024-11-05 through
2025-11-25), on one `Server` and one `Client`. Changes since 0.12.1 (`a0ae212`), including the
fixes merged to `main` after it (up to `234e412`), with before and after code:
[docs/migration.md](docs/migration.md).

### Breaking changes

- Align configuration names: OAuth `RetryPolicy` / `retryPolicy` become
  `AuthorizationLimits` / `authorizationLimits`; NetworkTransport uses `connectTimeout:`
  and reconnection `multiplier`, with mutable bounded delays and five total dial attempts
  (including the first), rather than five retries. The old 0.12 retry-count APIs have
  explanatory tombstones. Prerelease saved JSON `max*` keys become `maximum*`, while the
  0.12 `strict` key stays unchanged. Missing fields with defaults use those defaults;
  saved counts below their meaningful minimum or negative/non-finite durations throw.
  Subscription limits and input-request limits preserve zero as none allowed and clamp
  negative values to zero; attempt, round, and concurrency counts require at least one.
  Server configuration and its option rename `maximumResourceSubscriptions` to `maximumSubscriptionsPerStream`,
  covering resource URIs and task IDs separately. `serveAppResources` now requires
  registration before startup, matching `serveTasks` and `serveSkills`. Reconnection
  delays clamp independently, like `RetryPolicy`, and `maximumDelay` caps every wait.
  `CacheHint` clamps a negative `timeToLive` to zero, and a saved negative `ttlMs` throws.
- Align HTTP server APIs: rename `HTTPResponse.error(extraHeaders:)` to `headers:`
  with a 0.12 unavailable tombstone; make the prerelease stateless buffer constant internal.
  Stateful streams default to 15-second SSE keep-alives (disable with `keepAliveInterval: nil`),
  filter prepared versions to handshake revisions (SSE priming follows them), and echo the
  POST request ID in every error response, also after `disconnect()`.
  After `disconnect()`, both transports still run validators and responders first (the
  stateless transport now matches the stateful one). Server-card no-body
  responses use `.empty`; protected resource metadata adds HEAD/OPTIONS/405 routing,
  sorted JSON and explicit encoding-failure responses.
- Names follow the Swift API Design Guidelines; each renamed 0.12.1 symbol carries an
  `@available(*, unavailable)` tombstone with a compiler fix-it or message
  ([details](docs/migration.md#renamed-api)).
- `Notification` drops `Hashable` and `Codable` (keeping `Sendable`), and the SDK's notification
  types are now caseless `enum`s matching `Method`. Short names (`Method`, `Notification`,
  `HTTPRequest`, `HTTPResponse`, `Tool`, `Prompt`, `Empty`) keep their names; qualify
  `MCP.Method`, `MCP.Notification`, etc. where another module declares the same name
  ([details](docs/migration.md#name-collisions)).
- Swift `_meta` properties (with fix-it tombstones) and `_meta:` initializer labels (without
  tombstones) are renamed to `meta`; the JSON wire key remains `"_meta"`. `Ping`,
  `SubscribeToResource`, `UnsubscribeFromResource`, and `SetLoggingLevel` define dedicated
  `Result` structs carrying `meta: Metadata?` (instead of aliasing `Empty`)
  ([details](docs/migration.md#meta)).
- Handler registration and context: `Server.setHandler(for:_:)` and `Client.setHandler(for:_:)`
  replace `withMethodHandler` and pass `(Parameters, HandlerContext)`;
  `Client.setElicitationHandler(_:)` replaces `withElicitationHandler`; and
  `Server.currentHandlerContext` is removed (tombstoned). Inside a handler, use `context.notify`,
  `context.reportProgress`, `context.log`, and `context.request*` to reach the request's stream
  ([details](docs/migration.md#handler-registration-and-context)).
- Notification handlers: `addNotificationHandler(for:_:)` replaces `onNotification(_:handler:)` on
  `Server` and `Client`, returning a `NotificationHandlerRegistration` whose `remove()` stops
  delivery; `Client.addNotificationHandler(for:_:)` drops `async`
  ([details](docs/migration.md#notification-handlers)).
- `RequestContext` is renamed to `RequestHandle` (`requestID` → `id`), adds `progress` and
  `cancel(reason:)`, and makes its initializer internal (tombstoned)
  ([details](docs/migration.md#requesthandle)).
- Content blocks, roles and annotations are consolidated into `ContentBlock` (`Tool.Content` and
  `Prompt.Message.Content` are typealiases), `Role`, and top-level `Annotations`.
  `.text(_:annotations:meta:)` and `.resource(_:annotations:meta:)` drop their first labels
  (labeled patterns fail to compile), deprecated 0.12 short forms are unavailable, binary `image`
  and `audio` cases take unlabeled `Data` instead of base64 `String` (old `data: String` factories
  are unavailable; pattern matches bind `Data`), `Sampling.Message.Content.ContentBlock` `.text`,
  `.image`, and `.audio` carry `annotations` and `meta` matching `ContentBlock` (plus `textValue`),
  `.resourceLink(Resource)` replaces the six-argument case, and `Tool.Annotations` drops
  `ExpressibleByNilLiteral` ([details](docs/migration.md#content-blocks-roles-and-annotations)).
- `Client.Info` and `Server.Info` are unified into `Implementation` (`websiteUrl` → `websiteURL`).
  `Client.init(info:capabilities:configuration:)` and `Server.init(info:...)` accept
  `Implementation` for display metadata (`title`, `description`, `websiteURL`, `icons`, whose flat
  initializer parameters are unavailable); `Client.init(name:version:...)` and
  `Server.init(name:version:...)` remain available as shorthands; `name`/`title`/`version` directly
  on `Client` and `Server` are unavailable; `Client`'s `info` and `configuration` and `Server`'s
  `info` and `configuration` are `nonisolated let`; and `Client`'s and `Server`'s `capabilities`
  are actor-isolated `private(set)` ([details](docs/migration.md#implementation)).
- `MCPError.code` and `MCPError.serverError(code:)` are now `MCPError.Code` (`Comparable`,
  integer-literal) instead of `Int` ([details](docs/migration.md#mcperrorcode)).
- `MCPError` has seven new cases since 0.12.1 (`resourceNotFound`, `headerMismatch`,
  `missingRequiredClientCapabilities`, `unsupportedProtocolVersion`, and local lifecycle cases
  `notConnected`, `alreadyConnected`, `requestFinished`), its case set is frozen for 1.x, and
  `serverError` carries `data` ([details](docs/migration.md#mcperror-cases)).
- Optional `Bool?` capability and protocol flags (`listChanged`, `subscribe`, `isError`, `hasMore`,
  `isRequired`) became non-optional `Bool` defaulting to `false`
  ([details](docs/migration.md#capability-flags)).
- `HTTPResponse` is now a struct with `statusCode`, `headers`, frozen `Body` (`.empty`, `.data`,
  `.stream`), `bodyData`, and static factories; and `HTTPRequest.header(_:)` is renamed to
  `value(forHeader:)` ([details](docs/migration.md#http-server-types)).
- `Server.AdmissionCheck` passed to `Server.init(..., admissionCheck:)` replaces `initializeHook`
  on `Server.start(transport:initializeHook:)` (unavailable); `Server.start(transport:)` takes
  only `transport:` ([details](docs/migration.md#admission-check)).
- OAuth configuration and errors are reshaped: `OAuthConfiguration` uses grant-specific factories
  (`.authorizationCode`, `.clientCredentials`, `.jwtBearer`, `.enterpriseManaged`) with
  `private(set) var grantType` and mutable `EndpointOverrides` / `AuthorizationLimits` (`Hashable`);
  `TokenEndpointAuthentication.none(clientID:)` is replaced by
  `.publicClient(clientID:)`, `.dynamicRegistration`, `.unauthenticated` (default for `.jwtBearer`),
  and `.clientIDMetadataDocument(_:)`;
  `OAuthSigningKey` powers `.privateKeyJWT(clientID:key:lifetime:)` alongside
  `.privateKeyJWT(clientID:assertionProvider:)` and `DPoP(key:)`; `PrivateKeyJWTSigningAlgorithm` and
  `PrivateKeyJWTAssertionError` are removed; `OAuthProtectedResourceServerMetadata` is merged into
  `OAuthProtectedResourceMetadata` (`authorizationServers` is now `[String]?` instead of `[URL]`);
  `AccessTokenProvider` returns `OAuthAccessToken?`; `OAuthTokenExchange.Response` is `Codable`
  with a public initializer and `expiresIn: Duration?`;
  `OAuthAuthorizationDelegate.presentAuthorizationURL(_:redirectURI:)` receives `redirectURI`;
  `OAuthBearerChallenge` is renamed to `OAuthChallenge` (`Hashable`, fix-it tombstone) with
  `scopes: Set<String>?`; `OAuthScopeSelecting.selectScopes` takes `challengeScopes: Set<String>?`;
  `HTTPChallengeResult` properties are immutable `let`s; `KeychainOAuthTokenStorage` uses nested
  `StorageError` and `clearAll()`; and `OAuthAuthorizationError` is a struct (`CustomStringConvertible`,
  `Code: Codable`) with renamed codes (`protectedResourceMetadataDiscoveryFailed`,
  `clientIDMetadataDocumentNotSupported`, `insecureEndpoint`), removed `pkceS256Unavailable`,
  thirteen new codes (including `metadataUnavailable` with redacted URLs), `statusCode: Int?`, and
  unavailable value-taking factories
  ([OAuth configuration](docs/migration.md#oauth-configuration),
  [OAuthAuthorizationError](docs/migration.md#oauthauthorizationerror)).
- `TimeInterval` and `Int` millisecond APIs (`sessionIDWaitTimeout`, `retryInterval`,
  `backoffDelay(forAttempt:)`, `proactiveRefreshWindow`, `isExpired(at:skew:)`, `lifetime:`, etc.)
  now use Swift's `Duration` ([details](docs/migration.md#durations)).
- Extension points: `RequestStateCodec.seal(_:)` and `unseal(_:)` are `async throws`
  (`RequestStateProtection.unprotected`, `AESGCMRequestStateCodec.KeyError`), `SkillCatalog`
  methods take `context: Server.HandlerContext`, `TaskStore` adds pagination and conditional update
  methods, and `serveTasks(with:)`, `serveSkills(from:listsInResources:)` and
  `serveAppResources(_:listsInResources:)` must be called before `Server.start(transport:)`
  ([details](docs/migration.md#extension-points)).
- Defaulted initializer parameters moved after required parameters on `Tool` (with `execution:`
  before `meta:`), `GetPrompt.Result`, `Initialize.Parameters`, `CreateSamplingMessage.Parameters`,
  `CreateSamplingMessage.Result`, `Resource.Content`, `UIResource`, `AppResourceContents`,
  `TaskSnapshot`, and `TaskRecord` ([details](docs/migration.md#parameter-order)).
- Implementation helpers made internal: `OAuthURLValidator` (and `urlValidator:` parameters),
  `PKCE`, `OAuthAuthorizationCodeFlow`, `OAuthTokenExpirySkew`, `OAuthWWWAuthenticateParsing`,
  `DefaultOAuthWWWAuthenticateParser`, `OAuthAuthorizer.init(...challengeParser:...)`, the 14
  value-taking `OAuthAuthorizationError` factories, `InMemoryTransport.init(logger:)`,
  `Server.send(_ response:)`, and `RequestHandle.init` (all 0.12.1 symbols except
  `InMemoryTransport.init(logger:)` keep unavailable tombstones; `OAuthMetadataDiscovering` and
  `DefaultOAuthMetadataDiscovery` remain public)
  ([details](docs/migration.md#api-that-is-now-internal)).
- `Version.latest` (fix-it to `Version.latestHandshake`),
  `CreateSamplingMessage.ToolChoice.init(mode: Mode?)` (pass a `Mode`; `ToolChoice.mode` is now
  non-optional `Mode`), and `CreateElicitation.Parameters.Form.init(message:mode:requestedSchema:_meta:)`
  (`Form.mode` and `URLMode.mode` are now read-only `let` constants validated on decode; `Form.init`
  takes `includesMode: Bool = false`) are now unavailable tombstones
  ([details](docs/migration.md#renamed-api)).
- `Client.Capabilities.experimental` is `[String: Value]?`
  ([details](docs/migration.md#clientcapabilitiesexperimental)).
- Open structs instead of enums: `OAuthAuthorizationError`, `OAuthConfiguration.GrantType`,
  `OAuthConfiguration.TokenEndpointAuthentication`, `OAuthAccessToken.TokenType`,
  `OAuthTokenExchange.TokenType`, `BearerTokenValidator.Result`, `Elicitation.Mode`,
  `Elicitation.RequestedSchema.SchemaType`, `CreateElicitation.Result.Action`, `Icon.Theme`,
  `AESGCMRequestStateCodec.KeyError.Reason`, and
  `CreateSamplingMessage.ToolChoice.Mode` ([details](docs/migration.md#open-structs)).
- An `.unknown` case for kinds from a later revision on `ContentBlock`,
  `Sampling.Message.Content.ContentBlock`, `InputRequest`, `InputResponse`,
  `CreateElicitation.Parameters`, `CompletionReference`, and `Client.HandlerContext.Origin`
  ([details](docs/migration.md#unknown-kinds)).
- Public error type alignment: all public error types now conform to `LocalizedError` and
  `CustomStringConvertible` (`MCPError`, `OAuthAuthorizationError`, `RequestTimeoutError`,
  `HTTPStatusError`, `AppResourceError`, `SkillVerificationError`, `TaskCancelledError`,
  `InvalidRequestStateError`, `AESGCMRequestStateCodec.KeyError`, `SkillPackage.ValidationError`,
  `UIResource.ValidationError`, `Tool.HeaderParameter.AnnotationError`); `MCPError.Code` and
  `OAuthAuthorizationError.Code` conform to `Codable`; `AppResourceError` gains a public
  initializer and aligns `description` with `message`; `UIResource.ValidationError` and
  `SkillPackage.ValidationError` share `message` and public initializers; and
  `Tool.HeaderParameter.InvalidAnnotation` is renamed to `AnnotationError` (`Hashable`).
- The `Client` convenience methods (`listTools`, `listPrompts`, `listResources`,
  `listResourceTemplates`, `callTool`, `getPrompt`, `readResource`, `complete`) return result
  types; `startToolCall` replaces the `RequestContext` overload of `callTool`; `Client.initialize()`
  is unavailable ([details](docs/migration.md#client-convenience-methods)).
- `Client.connect(transport:)` returns `Client.ConnectionInfo`
  ([details](docs/migration.md#clientconnecttransport)).
- `Resource.Content` replaces its stored `text: String?` and `blob: String?` properties with
  `body: Resource.Content.Body` (`.text(String)` or `.blob(Data)`); `text` and `blob` are
  unavailable with compiler diagnostics pointing to `body`
  ([details](docs/migration.md#resourcecontent)).
- `Value.data(mimeType:_:)` and the `Data` RFC 2397 helpers (`Data.isDataURL(string:)`,
  `Data.parseDataURL(_:)`, `Data.dataURLEncoded(mimeType:)`) are removed: every JSON string,
  including `data:` URLs, decodes as `Value.string`, and binary MCP payloads use typed `Data`
  fields. `Value.dataValue` and the three `Data` helpers are unavailable with compiler
  diagnostics ([details](docs/migration.md#valuedata)).
- `Server.cancelRequest(_:reason:)` is removed (unavailable with a compiler diagnostic); cancel the
  task awaiting `requestSampling`, `requestElicitation`, or `listRoots` instead
  ([details](docs/migration.md#server-to-client-request-cancellation)).
- `HTTPClientTransport` throws `transportError(HTTPStatusError)` and
  `transportError(OAuthAuthorizationError)` instead of `internalError` with a message
  ([details](docs/migration.md#http-client-errors)).
- `HTTPClientAuthorizer` is no longer class-bound (`Sendable`, not `AnyObject`):
  `authorizationHeader(for:)` is `authorizationHeaders(for:method:) async throws`;
  `prepareAuthorization(for:session:)` is renamed `prepare(for:session:)` (with an empty default —
  custom authorizers that still define `prepareAuthorization` compile without it being called —
  and its thrown errors now fail the request rather than being ignored);
  `handleChallenge(_:session:)` takes `HTTPAuthorizationChallenge` and returns
  `HTTPChallengeResult`; `didReceiveResponse(headers:for:)` is `async`;
  `maxAuthorizationAttempts` is renamed `maximumAuthorizationAttempts`; and
  `validateEndpointSecurity(for:)` is removed from `HTTPClientAuthorizer` and `OAuthAuthorizer`
  because the transport always runs the check ([details](docs/migration.md#httpclientauthorizer)).
- `TokenStorage` and `InMemoryTokenStorage` are replaced by `OAuthTokenStorage` (not class-bound,
  keyed by canonical resource `URL`, with `async throws` `load(for:)`, `save(_:for:)`, and
  `clear(for:)`) and `InMemoryOAuthTokenStorage` ([details](docs/migration.md#oauthtokenstorage)).
- `OAuthScopeSelecting` refines `Sendable`.
- `HTTPClientTransport` has one initializer, with `maximumMessageLength:` after `configuration:`;
  its `requestModifier` is an optional `@Sendable (inout URLRequest) async throws -> Void`
  (`nil` by default) instead of `(URLRequest) -> URLRequest`
  ([details](docs/migration.md#httpclienttransport-requestmodifier)). `protocolVersion` defaults
  to `nil`, and the standalone GET opens only once a handshake revision is known; direct
  callers pass one or call `didNegotiate(protocolVersion:)`. A negative `sessionIDWaitTimeout`
  clamps to zero. URLSession `URLError` values stay unwrapped
  ([details](docs/migration.md#http-client-initialization-and-negotiation)).
- `Transport`: `logger` is `nonisolated`; `send(_:options:)` with `TransportSendOptions` replaces
  `send(_:)` as the requirement; `receive()` is `async`; seven defaulted protocol hooks replace
  concrete transport downcasts; `HTTPContextProviding` is removed (`httpRequestContext(for:)` is
  renamed `httpRequest(for:)`); `HTTPClientTransport.updateNegotiatedProtocolVersion(_:)` is
  renamed `didNegotiate(protocolVersion:)`
  ([details](docs/migration.md#transport-protocol)).
- `HTTPRequestValidationPipeline` and `validationPipeline:` are removed in favor of
  `validators:` (defaulting to `defaultValidators`), and `HTTPRequestValidator.validate`,
  `BearerTokenValidator.TokenVerifier` (renamed from `TokenValidator`),
  `BearerTokenValidator.ChallengeScopeProvider`, `BearerTokenValidator.RequirementPredicate`, and
  `StandardValidationPipeline.validate` are `async`
  ([details](docs/migration.md#async-http-request-validation)).
- `NetworkTransport.Heartbeat`, `HeartbeatConfiguration`, `BufferConfiguration` and the old
  five-parameter initializer are removed in favor of
  `init(connection:maximumMessageLength:connectTimeout:reconnection:logger:)`; reconnection is
  off by default (`.default` → `.enabled`, `enabled` → `isEnabled`, `maxAttempts` →
  `maximumAttempts`, `backoffDelay(for:)` → `backoffDelay(forAttempt:) -> Duration`) and heartbeats
  are no longer sent. `connect()` and `send(_:options:)` failures throw `MCPError.transportError`
  wrapping the `NWError`. `MCPError.isResourceTemporarilyUnavailable(_:)` is removed
  ([details](docs/migration.md#networktransport-and-mcperrorisresourcetemporarilyunavailable)).
- `Server.waitUntilCompleted()` is renamed `Server.waitUntilFinished()` and is now `async throws`
  (add `try`); `Server.start` throws `MCPError.alreadyConnected` on overlapping starts and
  `MCPError.connectionClosed` when `stop()` is called while connecting
  ([details](docs/migration.md#serverwaituntilfinished)).
- `Client.withBatch(body:)` is now `@discardableResult withBatch(isolation:body:)`, generic over
  `R: Sendable`, and `Client.Batch` is a `Sendable` struct whose `add(_:)` (replacing
  `addRequest(_:)`) returns `RequestHandle` and throws `MCPError.requestFinished` after
  `withBatch` returns ([details](docs/migration.md#clientwithbatchisolationbody-and-clientbatch)).
- Clients connect with `ProtocolMode.automatic`: `server/discover` at 2026-07-28, then
  `initialize` for older servers. Servers serve both eras by default.
- `Version.supported` lists 2026-07-28; `Version.handshake` lists the `initialize` revisions
  ([details](docs/migration.md#clients-connect-at-2026-07-28)).
- `Response.id` (and its `Identifiable.ID` type) changed from `ID` to `ID?` so JSON `"id": null`
  on unattributed error responses is distinct from `""`; unwrap `response.id` where non-optional
  `ID` is expected ([details](docs/migration.md#responseid)).
- Swift 6.2.3 tools are required.
- The minimum platforms are macOS 15, Mac Catalyst 18, iOS 18, tvOS 18, watchOS 11 and
  visionOS 2 (were macOS 13, Mac Catalyst 16, iOS 16, tvOS 16, watchOS 9 and visionOS 1). For
  older deployment targets, stay on 0.12 ([details](docs/migration.md#platforms)).

What still compiles: `.text("Hello")` is the case itself again; integer comparisons, switches,
ranges, and literals against `MCPError.code` (`error.code == -32600`, `case -32600:`,
`case -32099 ... -32000:`, `.serverError(code: -32000, ...)`); reads through an optional parent
capability (`caps.tools?.listChanged`); trailing-closure `withBatch`; `try await client.send(request).value`;
and `MCP.Method`-qualified conformances.

Behavior that can break working code ([docs/migration.md](docs/migration.md#behavior-changes)):

- Omitting `capabilities:` (`nil`, the new default) on `Server.init` now derives capabilities
  automatically from handlers registered via `setHandler(for:_:)` instead of leaving capabilities
  empty; pass `capabilities: []` to disable handler derivation (SDK extensions such as
  `serveTasks`, `serveSkills`, and `serveAppResources` still add their own extension capabilities)
  ([details](docs/migration.md#omitted-server-capabilities-are-derived-from-handlers)).
- Cancelling a task awaiting `RequestHandle.value` now cancels the underlying request (0.12.1's
  `Task.value` was passive); wrap in `Task { try await handle.value }.value` to wait without
  cancelling ([details](docs/migration.md#requesthandle)).
- Operations on `Server.HandlerContext` throw `MCPError.requestFinished` after the handler returns
  and `CancellationError` after the request is cancelled
  ([details](docs/migration.md#handler-registration-and-context)).
- Explicit `false` capability and protocol flags re-encode as absent (`{}`)
  ([details](docs/migration.md#capability-flags)).
- A JSON-RPC response with `"id": null` and a `result` is refused, and `""` is no longer confused
  with `null` ([details](docs/migration.md#icon-themes-response-errors-and-task-equality)).
- `Server.AdmissionCheck` runs before `initialize` (including custom `Initialize` handlers),
  every 2026-07-28 request, every sessionless handshake request behind
  `StatelessHTTPServerTransport`, and any handshake request received before a session is
  initialized ([details](docs/migration.md#admission-check)).
- `HTTPClientAuthorizer.didReceiveResponse(headers:for:)` receives the URL that answered (after
  redirects), not the initial request URL ([details](docs/migration.md#httpclientauthorizer)).
- A -32042 error whose data cannot be represented by `urlElicitationRequired` now decodes as
  `serverError` and keeps its data, including metadata, other keys and undecodable elicitation
  items. Match `error.code == .urlElicitationRequired` to handle either case.
- An undecodable direct peer result now throws `ResultDecodingError` with the expected type,
  raw result and underlying decoding error instead of an empty internal type mismatch error.
  Task result methods also throw it instead of a bare decoding error or a generic missing-result
  error. This local error is separate from `MCPError`.
- After an established session ends and validation passes, its transport returns 400 without a
  session ID and 404 with any session ID.
- `MCPError` decoding: -32000 and -32001 decode as `serverError`, -32602 with `data.uri` as
  `resourceNotFound`, and the standard cases without `data.detail` drop their own message text
  ([details](docs/migration.md#mcperror-decoding)).
- A request whose parameters do not decode fails with -32602 instead of -32603.
- A `sampling/createMessage` handler sees `includeContext` capped at
  `Client.Configuration.maximumContextInclusion`, which defaults to `.none`. Set
  `maximumContextInclusion: .allServers` for the previous behavior
  ([details](docs/migration.md#sampling-handlers-see-includecontext-capped-at-none)).
- `StatefulHTTPServerTransport` answers an unsupported `MCP-Protocol-Version` with -32022 instead
  of -32600.
- Authorization server metadata whose `issuer` does not match fails discovery
  (`authorizationServerIssuerMismatch`) instead of being used.
- An OAuth URL a server names (a challenge's `resource_metadata`, the listed authorization
  servers, and the endpoints in authorization server or identity provider metadata, including the
  one `OAuthTokenExchange.discoverTokenEndpoint(forIssuer:session:)` returns) may be on a loopback
  host only when that server is, and fails with `privateIPAddressBlocked` otherwise. Set
  `endpointOverrides` for a local authorization server used with a remote MCP endpoint
  ([details](docs/migration.md#authorization)).
- `DefaultOAuthMetadataDiscovery.canonicalResourceURI(from:)` normalizes resource URIs per RFC
  3986 §6 (lowercase scheme and host, dot segments collapsed, trailing slash stripped, hostless
  URLs such as `https:///` rejected), including `endpointOverrides.resource`; servers where a
  trailing slash is significant can pass a custom `OAuthMetadataDiscovering`. Reloaded tokens
  after a resource key change are checked against the listed authorization servers and DPoP
  requirements, and DPoP nonce keys normalize host case and omit default ports `443`/`80`
  ([details](docs/migration.md#authorization)).
- `HTTPClientTransport` sends `Authorization`, `Proxy-Authorization`, `Cookie`, and
  `Mcp-Session-Id` only on same-origin redirects (also separating credentials from
  `URLSessionConfiguration.httpAdditionalHeaders` so they never reach cross-origin redirects or
  the authorizer's own requests), re-authorizes same-origin hops (fresh DPoP proofs; no stale
  `Authorization` when empty), refuses non-HTTP(S), `https`→`http`, and remote↔loopback/unspecified
  redirects, fails credential-less `401`/`403` after a cross-origin redirect with
  `protectedResourceMismatch`, and does not mark a live session expired on a `404` from a
  redirected hop that did not send `Mcp-Session-Id`
  ([details](docs/migration.md#http-client-transport)).
- `connect()` after `disconnect()` throws `MCPError.connectionClosed` (and a second `connect()`
  throws `MCPError.alreadyConnected`) on all SDK transports (`HTTPClientTransport`,
  `StdioTransport`, `NetworkTransport`, `InMemoryTransport`): create a new transport to reconnect.
  Sends before `connect()` throw `MCPError.notConnected`, and sends after `disconnect()` or peer
  close throw `MCPError.connectionClosed`.
- `StdioTransport` read errors finish the receive stream with `MCPError.transportError` instead
  of ending it like end of input, and `StdioTransport` no longer mutates `O_NONBLOCK` on its
  descriptors.
- `StatefulHTTPServerTransport` rejects `Last-Event-ID` counter `0` (emitted counters start at 1).
- `HTTPClientTransport` ignores `Mcp-Session-Id` on replies to 2026-07-28 requests and on
  transports configured for 2026-07-28 (handshake `initialize` fallback still records it).
- `ID`, `ProgressToken`, task IDs and owners, method names, SEP-2243 request headers and
  argument keys, resource subscription URIs and `RequestState` audiences compare by exact Unicode
  scalars rather than Swift canonical equivalence
  ([details](docs/migration.md#exact-code-point-matching-and-32-bit-safety)).
- `Client.connect(transport:)` disconnects and throws `internalError` when the server answers
  `initialize` with a version that is not in `Version.handshake`. The client used that version
  before.
- In strict mode, `Client.subscribeToResource(uri:)` and handshake `unsubscribeFromResource(uri:)`
  now require `resources.subscribe == true` and throw `methodNotFound` (-32601) when `subscribe` is
  `false` or omitted.
- `Server.requestSampling`, `requestElicitation`, and `listRoots` (and their counterparts on
  `Server.HandlerContext`) withdraw the request (`notifications/cancelled`) and throw
  `CancellationError` when their awaiting task is cancelled
  ([details](docs/migration.md#server-to-client-request-cancellation)).
- Binary image/audio `data` and resource `blob` fields decode as standard RFC 4648 §4 base64
  (accepting ASCII whitespace and omitted trailing `=` padding). Non-standard URL-safe base64
  (`-`, `_`), invalid base64, or a `Resource.Content` item with both or neither of `text` and
  `blob` fails decoding of the containing result with `DecodingError.dataCorrupted`.
- `Client.Configuration` and `Client.Configuration.TaskOptions` encode durations as
  whole-millisecond JSON keys (`discoveryTimeoutMs`, `minimumPollIntervalMs`,
  `maximumPollIntervalMs`, `defaultPollIntervalMs`, `requestedTimeToLiveMs`) instead of Swift
  `Duration`'s `[high, low]` attosecond form.

### Features

- Add opt-in server request admission with `maximumConcurrentRequests` and
  `maximumQueuedRequests`, bounded FIFO waiting, and independent ping capacity.
- Configure received-message limits on `StdioTransport` and `HTTPClientTransport` with
  `maximumMessageLength` (16 MiB by default; `Int.max` removes the limit).
- Signed Apple apps can persist OAuth access and refresh tokens with `KeychainOAuthTokenStorage`.
  Call `verifyAccess()` to check write and delete access for the configured group at launch.
- High-level `Server` registration API: `addTool` (raw `[String: Value]`, typed `Decodable`,
  structured `Decodable`+`Encodable`, and `FoundationModels.Tool` / `Generable` overloads),
  `addPrompt`, `addResource`, `addResourceTemplate` (with ReDoS-free RFC 6570 `{var}`, `{+var}`,
  and `{/var}` URI template matching, throwing `MCPError.invalidParams` on malformed or
  unsupported templates), and `addCompletion` (with `CompletionReference.prompt(named:)` /
  `.resource(uri:)` factories and automatic 100-item clamping), returning weak-referenced
  registration handles (`ToolRegistration`, `PromptRegistration`, `ResourceRegistration`,
  `ResourceTemplateRegistration`, `CompletionRegistration`) alongside `remove*` methods,
  `registered*` / escape-hatch dispatch helpers, automatic capability enablement, `list_changed`
  notifications across both protocol eras, `HandlerContext.inputResponses` / `requestState` for
  multi round-trip requests, `serveSkills(_:listsInResources:)` and incremental
  `InMemorySkillCatalog.add(_:)` / `remove(uri:)`, and `Tool.init` defaulting `inputSchema` to
  `["type": "object"]`.
- Dynamic server capabilities: `Server.init` defaults `capabilities:` to `nil` and automatically
  derives capabilities from application handlers registered with `setHandler(for:_:)`, merged with
  SDK extensions (`serveTasks`, `serveSkills`, `serveAppResources`); pass explicit `capabilities:`
  (including `[]`) to disable derivation.
- 2026-07-28: per-request `_meta`, `DiscoverServer` (`server/discover`), `OpenSubscriptionStream`
  (`subscriptions/listen` — preserves custom notification `_meta` across every matching subscriber
  while stamping `io.modelcontextprotocol/subscriptionId` per stream; avoid attaching
  caller-private metadata to broadcast notifications), `StatelessHTTPServerTransport`,
  `resultType`, multi round-trip requests (`InputRequirement`, with optional `meta` on
  `InputRequest.listRoots(meta:)` and `InputRequest.elicitation(..., meta:)`) with sealed
  `requestState`, `Mcp-Method`/`Mcp-Name`/`Mcp-Param-*`
  headers, cache hints, `extensions`, error codes -32020 to -32022.
- `RequestHandle.progress` (`AsyncSequence` of progress updates) and `RequestHandle.cancel(reason:)`;
  `NotificationHandlerRegistration.remove()`.
- `Client.connectionInfo`, `Client.isConnected`, `Client.waitUntilDisconnected()`,
  `Client.HandlerContext` (with `Origin`, `method`, `serverCapabilities`, `serverInfo`, and
  `profile`), `Client.discoverServer(meta:)`, `Client.submitToolCall(name:arguments:meta:)`
  (returning frozen `Client.ToolCallSubmission`), and `Client.perform(_:)`.
- `Notification.message` factories accept optional `meta:`, and `UpdateTask.Result` and
  `CancelTask.Result` preserve `_meta` on 2026-07-28 acknowledgements.
- Client timeouts and retries: `RequestTimeout` (with `resetsOnProgress` and
  `maximumTotalDuration`), `RequestTimeoutError`, `RetryPolicy` (with exponential backoff,
  jitter, RFC 9110 `Retry-After` handling, transient error classification, and protocol
  idempotency gating), `Client.Configuration` options (`connectTimeout`, `requestTimeout`,
  `retryPolicy`), `RequestHandle.value(timeout:)`, `Client.withTimeout(_:operation:)`, and
  `Client.withRetry(policy:shouldRetry:operation:)`.
- Local lifecycle `MCPError` cases (`notConnected`, `alreadyConnected`, `requestFinished`) and
  `MCPError.Code: Comparable`.
- `HTTPServerTransport` protocol, `HTTPResponse` struct with frozen `Body`, `Tool.HeaderParameter`
  (`Tool.headerParameters()`), and SEP-2243 constants on `HTTPHeaderName`.
- `Metadata` read-write subscript and dictionary literal conformance; `ProgressToken` string and
  integer literal conformances.
- Array-literal descriptors and static presets for `Server.Capabilities` (`Capability`, nested
  `.enabled`/`.all` presets), `Client.Capabilities` (`Capability`, nested `.enabled`/`.all`
  presets), `Server.Configuration` (`Option`, `.handshake`), `Client.Configuration` (`Option`,
  `.handshake`), `TaskManager.Configuration` (`Option`, `.default`), `CreateElicitation.Result`
  (`.accept`/`.decline`/`.cancel`), `CreateElicitation.Parameters` (`.form`/`.url`),
  `InputRequest.elicitation(message:url:elicitationID:meta:)`, `CreateSamplingMessage.ToolChoice`
  (`.auto`/`.required`/`.disabled`), `SkillsExtensionSettings`, `UIExtensionSettings`,
  `UIResourceMetadata.CSP` (`Directive`), `UIResourceMetadata.Permissions` (`Permission`),
  `SubscriptionFilter` (`Entry`, `.allListChanges`), `Tool.Annotations` (`Hint`), `Tool.Execution`
  (`.taskForbidden`/`.taskOptional`/`.taskRequired`), `CallTool.Result` (`.text`/`.error`/`.image`/
  `.audio`/`.resource`/`.resourceLink`/`.structured` and array literals), collection-returning
  handler results (`ListTools.Result`, `ListResources.Result`, `ListResourceTemplates.Result`,
  `ReadResource.Result`, `ListPrompts.Result`, `GetPrompt.Result`, `ListRoots.Result`,
  `Complete.Result`), `ContentBlock.textValue`, typed notification factories
  (`ResourceUpdatedNotification.message(uri:meta:)`,
  `ElicitationCompleteNotification.message(elicitationID:meta:)`), `Method.request(id:meta:)` for all
  `NotRequired` methods, `Client.Configuration.MultiRoundTripOptions` (`.enabled`/`.disabled`),
  `Client.Configuration.TaskOptions` (`.enabled`), and `Client.SkillLoadingOptions` (`.default`).
- Elicitation schema defaults (SEP-1034): `Elicitation.RequestedSchema.defaultValues` extracts valid
  elicitation content defaults (`string`, `number`, `boolean`, or `string[]`) from form properties.
- Tasks for `tools/call` at 2025-11-25 (SEP-1686) and the 2026-07-28 tasks extension
  (SEP-2663): `Server.serveTasks(with:)`, `Server.HandlerContext.runAsTask(timeToLive:pollInterval:_:)`,
  `TaskManager`, `TaskStore` (with pagination `records(owner:startingAt:limit:)` and conditional
  update `update(_:ifUnchangedFrom:)`), and `PrincipalResolver` on the server;
  `Client.Configuration.tasks`, `callTool` that drives a task, and `TaskHandle` on the client.
  A `tools/call` cancelled after the server created its task, also while the answer is on its
  way, sends `tasks/cancel` for that task. Over `HTTPClientTransport` at 2026-07-28 the
  cancellation closes the response stream, and an answer the client has not read by then is
  lost: that task keeps running.
- `Client.Configuration.maximumContextInclusion` caps the `includeContext` a sampling handler sees,
  and `Sampling.ContextInclusion` is `Comparable`.
- The skills extension (SEP-2640): `Server.serveSkills(from:listsInResources:)`, `SkillCatalog`,
  `SkillPackage` and `InMemorySkillCatalog` (`replaceSkills(with:)`) on the server; `listSkills`,
  `getSkill`, `readResourceDirectory` and `loadSkill`, which verifies size, digest and frontmatter,
  on the client.
- Authorization: `OAuthConfiguration` grant-specific factories (`.authorizationCode`,
  `.clientCredentials`, `.jwtBearer`, `.enterpriseManaged`), `OAuthSigningKey`, `DPoP.ephemeral()`,
  `HTTPAuthorizationChallenge.bearerChallenge` and `.dpopChallenge`, issuer checks (RFC 8414,
  RFC 9207), `application_type`, authorization server migration, the JWT bearer grant,
  enterprise-managed authorization with token exchange, workload identity, and DPoP.
- Sampling with tools (SEP-1577): `Server.requestSampling` takes `tools` and `toolChoice`. Server
  and client check the `sampling.tools` and `sampling.context` capabilities and the rules for
  tool uses and tool results.
- Request association (SEP-2260): a sampling or elicitation request sent on `Server` outside a
  handler context logs one warning for each method. At 2025-11-25 it is still sent. At 2026-07-28
  a request to the client throws -32600, also from code that handles no request.
- A stateless request refused with -32601 because the server does not declare its capability logs
  a warning once for each method when the application registered a handler or high-level
  registration for it.
- Tool names (SEP-986): `Tool.isValidName(_:)`; server and client log a warning once for each
  listed name that does not have the format of the specification.
- Foundation Models, on macOS 26, iOS 26, visionOS 26 and watchOS 27 and later
  ([#135](https://github.com/modelcontextprotocol/swift-sdk/issues/135),
  [#169](https://github.com/modelcontextprotocol/swift-sdk/issues/169)): `Tool` initializers
  that take `Generable` argument and output types or a `FoundationModels.Tool`,
  `CallTool.Parameters.arguments(as:)`, `CallTool.Result(_:)` and `call(_:)` on a
  `FoundationModels.Tool` on the server; `Client.listLanguageModelTools(approval:)`,
  `Client.LanguageModelTool` and `GenerationSchema(jsonSchema:name:)` on the client; conversions
  between `Value` and `GeneratedContent`. The framework is weak-linked: the deployment targets do
  not change.
- Server Cards (SEP-2127): `ServerCard`, `ServerCardResponder`, which serves a card at
  `<endpoint>/server-card`, and `ServerCard.fetch`, which reads one.
- MCP Apps (SEP-1865): `Server.serveAppResources(_:listsInResources:)` serves `ui://` views,
  `Tool.ui` and `Resource.ui` read and write `_meta.ui`, and `Client.readAppResource` reads a view
  with its effective metadata and Content Security Policy. No View-Host bridge.
- A built-in `logging/setLevel` handler that filters `Server.log`.
- `Server.setSubscriptionPrincipal(_:)` and `Server.Configuration.maximumSubscriptionStreamsPerPrincipal`
  (default 100) cap the `subscriptions/listen` streams one principal may hold, so one caller of a
  shared server cannot take every stream.
- `HTTPRequest.init(method:headerFields:body:path:)` takes the header field lines as received and
  `HTTPRequest.values(forHeader:)` returns each line's value, so the HTTP server transports refuse
  a repeated `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` or `Mcp-Param-*` header at
  2026-07-28 (-32020) without guessing from commas. A repeated `MCP-Protocol-Version` that names
  only handshake revisions keeps -32022. Adapters should switch to it; the SwiftNIO example does.
- `Server.AdmissionCheck` (`admissionCheck:` on `Server.init`), `BearerTokenValidator.Result.tokenInfo`,
  and `HTTPClientAuthorizer.handleChallenge(_:session:)`, which receives an
  `HTTPAuthorizationChallenge` (carrying status, headers, endpoint, operation key, the
  `Authorization` header the request sent, and parsed `bearerChallenge`/`dpopChallenge`) and
  returns an `HTTPChallengeResult` (`.retry`, `.retryWithDPoPNonce`, or `.unhandled`).
- `TransportSendOptions` (`relatedRequestID`, `headers`), `Transport.send(_:options:)`, seven
  defaulted transport protocol hooks, and `TransportWrapper`, through which the client hands
  `Mcp-Param-*` headers and per-request routing to any transport and wrapping transports forward
  every hook automatically.
- `SubscribeToResource.Parameters.init(uri:meta:)` and
  `UnsubscribeFromResource.Parameters.init(uri:meta:)` are public, and
  `Client.subscribedResourceURIs` lists active handshake subscriptions in addition to 2026-07-28
  listen streams.
- `StatefulHTTPServerTransport(sessionPrincipal:)` binds a session to the principal of the
  `initialize` request that created it; requests from another principal get the 404 of an unknown
  session.
- `StatefulHTTPServerTransport.closeSSEStream(for:)` closes an in-flight request's live SSE stream
  once an event ID has been emitted to prompt client `Last-Event-ID` reconnection mid-call
  (SEP-1699).
- From `main` after 0.12.1: `Implementation` carries `description`, `websiteURL` and `icons`, sent
  in `serverInfo` and, at 2026-07-28, in the `_meta` server info of every result, with `data:` icon
  URLs as written (#258); `Value.numberValue` reads `.int` and `.double` as `Double` (#226);
  `Value.init(encoding:)` takes any `Encodable` instead of `Codable` (#227).
- The full list, with the specification references: [ROADMAP.md](ROADMAP.md#implemented-in-100).

### Fixes

- `HTTPClientTransport.defaultConfiguration` sets `urlCache = nil` and
  `requestCachePolicy = .reloadIgnoringLocalCacheData`, avoiding on-disk `URLCache` I/O for
  uncacheable JSON-RPC traffic while leaving cookies unchanged.
- `HTTPClientTransport.send(_:options:)` cancels any superseded in-flight POST with the same
  request ID, preserves the replacement's tracking entry on cleanup, and clears stale completed
  authorization records for the reused ID.
- `StatefulHTTPServerTransport.handleRequest(_:)` and
  `StatelessHTTPServerTransport.handleRequest(_:)` return HTTP 503 (`MCPError.notConnected`) for
  MCP requests that pass validation before `connect()`.
- `StatefulHTTPServerTransport` emits `: keep-alive` SSE comments on the consumer side while a
  caller waits on an idle stream, so keep-alives never enter the bounded live-stream buffer or
  detach slow/replaying streams.
- `HTTPClientTransport` SSE reconnection backoff (after the first retry) and `NetworkTransport`
  reconnection backoff apply equal jitter at the sleep sites while keeping `reconnectDelay` and
  `ReconnectionConfiguration.backoffDelay(forAttempt:)` deterministic.
- Incoming server-to-client requests cancelled before dispatch begins on `Client` no longer send a
  `methodNotFound` reply.
- HTTP server transports now return header validation errors before malformed-body errors.
  On unsupported methods, validator responses with status 2xx, 304, Bearer challenge 400,
  401, 403, 405, 421, 500 or 503 take precedence over the transport's 405.
  The stateful transport omits the session ID from validator responses, echoes it in
  transport-owned errors only when the request carried the exact ID, and no longer logs raw IDs.
- A refused `initialize` on the stateful transport closes the dropped session's streams and
  forgets its stored events, so a session created next on the transport receives none of them.
- Prompt message content blocks keep `annotations` and `meta`, and `resourceLink` blocks keep
  `size`, `icons`, and `meta`.
- `Response.id` (`ID?`) represents JSON `null` distinctly from `""`, and rejects a `null` ID on a
  `result` response with `DecodingError.dataCorrupted`.
- `HTTPAuthorizationChallenge.operationKey` includes the tool name for `tools/call` (for example
  `"tools/call fetch"`), so scope step-up tracking distinguishes different tools.
- A stopped `Server` is released; every started server leaked before.
- On Linux, `HTTPClientTransport` reads responses as they arrive and handles server-sent events,
  so streamed results, server-to-client requests and notifications arrive as on Apple platforms.
- A 4xx reply (other than 401, 403, 408 and 429) with the request's JSON-RPC error delivers that error;
  408, 429 and 5xx fail with the status error.
- A refresh token goes only to the authorization server that issued it, and concurrent OAuth
  challenges run one at a time.
- Server-to-client requests run off the receive loop, at most four at a time, and can be cancelled.
  The client answers a server `ping`, at once, instead of -32601.
- When the transport ends its receive stream, pending requests fail with `connectionClosed`
  instead of waiting forever; `connect(transport:)` on a connected client disconnects the previous
  transport.
- `data:` URL strings in messages arrive as sent instead of rewritten as base64 `data:` URLs.
- A decoded standard error equals the error that was sent, without its message text repeated.
- OAuth: a challenge keeps the stored tokens when the authorization server metadata cannot be
  read, proactive renewal tries each token once, a failed client registration is tried again,
  `http://[::1]` counts as loopback, more private address forms are blocked, error descriptions
  redact URL userinfo, query, and fragment, and `private_key_jwt` signing uses `Int64`
  `NumericDate`s with a positive `Duration` lifetime and rejects `Int64` overflow.
- OAuth dynamic client registration (RFC 7591): negotiates `token_endpoint_auth_method` from
  `token_endpoint_auth_methods_supported` per grant type (`client_secret_basic` default for
  `.clientCredentials`, `"none"` first for `.authorizationCode`, omitted when none of the
  supported methods are advertised); adopts issued `client_secret` and `client_secret_expires_at`
  (`Int64`), resetting credentials on expiry or server switch; rejects empty `client_id`,
  missing secrets, or unsupported methods with `registrationResponseInvalid` (including `detail`)
  and caches the rejection per issuer so subsequent challenges do not create orphaned clients;
  and refreshes stored `.dynamicRegistration` tokens after relaunch as a public client when
  `token.clientID` is present and issuer-matched.
- HTTP redirects: `HTTPClientTransport`, OAuth discovery/token requests, and `ServerCard.fetch`
  separate credentials from `URLSessionConfiguration.httpAdditionalHeaders` and keep them
  same-origin; on Linux `HTTPClientTransport` follows up to 20 redirects itself, preserving
  307/308 bodies and stripping representation headers and `Host` when 301/302/303 rewrite to `GET`.
- `HTTPStatusError`'s `debugDescription` names the response headers without their values.
- An `HTTPClientTransport` dropped without `disconnect()` is released and stops its GET stream;
  before, it was never released and, with `opensStandaloneStream: true`, kept reconnecting.
- A `connect(transport:)` that throws disconnects the transport and stops the receive loop;
  before, both kept running and kept the client and the transport alive.
- Every target builds for iOS: the interop client and the `HelloClient` example no longer use
  `Process` on iOS, tvOS, watchOS or visionOS. CI builds every target for the iOS device SDK and
  runs the tests on an iOS simulator; `scripts/ci/apple-platform.sh` also takes tvOS, watchOS,
  visionOS and Mac Catalyst, which CI does not check.
- A message with a `method` and a string or integer `id` that also has a `result` or an `error`
  is a response when it reads as one, as `Server` and `Client` already read a single such
  message: the HTTP server transports accept it (HTTP 202) and give it to `Server`, so an answer
  to a server request that carries an extra `method` completes that request. A JSON-RPC batch
  item reads the same way, instead of being served as a request. Before, neither HTTP transport
  answered the POST, the stateful one kept the request's state until the session ended, an
  `initialize` with a `result` opened a session, and the stateless one gave the answer to
  `Server` under another `id`, so its request was never completed. One that does not read as a
  response, such as `"error": 5`, gets -32600 with its `id` (HTTP 400) over HTTP and in a batch,
  while a single one on stdio, Network and in-memory transports is served by `Server` as before.
- A request whose `id` is not a string or an integer (`null`, `1.5`, `[]`, `true`, `1e20`), or
  whose `jsonrpc` is not `"2.0"`, gets -32600 (HTTP 400) instead of being taken for a notification
  and left unanswered. `""` is a valid id: the HTTP transports serve it, and `Request` no longer
  decodes a `null` id as `""`. In a JSON-RPC batch each invalid item gets its own -32600 and the
  other requests are still answered; a response in a batch answers the server's request it names
  instead of failing the batch.
- The HTTP server transports and `Server` answer JSON that is not a JSON-RPC message (a scalar,
  an array over HTTP, an object with no `method`, `result` or `error`) with -32600 instead of
  -32700, which is kept for a body that is not JSON. A response whose `jsonrpc` is not `"2.0"`
  gets -32600 (HTTP 400) instead of 202, and is answered with `"id": null`, alone or in a batch.
  An error response with `"id": null` and without a `result` (JSON-RPC 2.0 §5) is accepted with
  202 instead of 400, and gets no reply in a batch; on `Client`, invalid batch items no longer
  drop valid sibling responses and empty response batches `[]` are logged as unexpected.
- A server-to-client request answered with a message `Server` cannot read fails with -32603 instead
  of waiting forever, on every transport, alone or in a batch. Over HTTP the answer still gets
  400 when its `jsonrpc` is not `"2.0"`. `Client` likewise fails its request on an answer whose
  `method` is not a string.
- A request whose `id` can be read but whose `params` cannot, such as one holding a number out of
  range (`1e400`), gets -32600 with its `id` instead of -32700 with `"id": null`. Over the
  stateful HTTP transport its POST got no answer.
- A server that serves no handshake revision answers a request that names no `_meta` protocol
  version with -32602 (HTTP 400) and `data.supported`, not -32022 or -32601: the field is required,
  not unsupported. A `progressToken` that is not a string or an integer gets -32602 in every
  revision instead of being ignored.
- `BearerTokenValidator` answers credentials of another scheme (`Basic …`) with 401 and the
  Bearer challenge, as for no credentials, instead of 400 without one; a malformed Bearer header
  and `.malformedRequest` get 400 with `WWW-Authenticate: Bearer error="invalid_request"` and
  `resource_metadata` (RFC 6750 §3.1).
- `OriginValidator.localhost()` and `localhost(port: 80)` accept a loopback `Host` or `http://`
  `Origin` without a port, which means the scheme's default port, 80 for `http` (RFC 9110
  §4.2.1); before, both refused it with 421 or 403. `localhost(port:)` with another port still
  refuses a value without a port, and every port refuses `https://localhost`.
- A `subscriptions/listen` stream the server ends (`closeSubscriptions()`, `stop()`) is followed,
  after its result, by `notifications/cancelled` for the listen request on stdio and other
  message-stream transports, as cancellation.mdx requires; `stop()` sends both before it
  disconnects the transport. Over HTTP the end of the response stays the teardown.
- An `x-mcp-header` annotation off the `properties` chain (under `items`, `anyOf`, `$defs` or
  another subschema keyword, or on the root) makes the tool invalid: the client drops it from
  `tools/list` and the server hides it, as streamable-http.mdx requires. Before, it was ignored.
  One nested deeper than 32 levels of subschemas is still ignored.
- `HTTPRequest.value(forHeader:)` joins the values of keys that differ only in case, in key order;
  it returned whichever the dictionary listed first. At 2026-07-28 a repeated
  `MCP-Protocol-Version` or `Mcp-Method` (joined with commas by the adapter, RFC 9110 §5.3) gets
  -32020 (HTTP 400) instead of -32022 or a match on one copy. `HTTPRequest.headers` documents the
  joining.
- `StatelessHTTPServerTransport` checks `MCP-Protocol-Version` against the versions of its server
  (`Server.Configuration.protocolVersions`), so -32022 lists those; it listed every version the
  SDK implements.
- A response the client cannot decode (an error `code` that is a string, no `jsonrpc`) fails the
  request it names with `internalError("The server sent an invalid response")` instead of leaving
  it to wait for its timeout, and the warning logs a sanitized prefix, not the whole message.
- Outbound millisecond duration conversions (`timeToLive`, `pollInterval`) clamp negative durations
  to `0` and saturate at `Int.max` instead of trapping on overflow, while lenient decoding returns
  `nil` for negative or out-of-range values and clamps values above `Int.max` on 32-bit platforms;
  `TaskRecord` and `CacheHint` pin their `CodingKeys`; task RFC 3339 timestamps (`createdAt`,
  `lastUpdatedAt`) clamp store dates outside `1970-01-01T00:00:00Z...9999-12-31T23:59:59Z` (and
  `NaN` to the epoch) so encoded timestamps are always valid four-digit-year dates.
- `Server` answers a request whose `id` is already in flight with -32600 and runs no handler for
  it, also for a batch item, including a second item of one batch with the same `id`. Before, the
  duplicate replaced the first request's entry, so `notifications/cancelled` stopped the wrong
  handler and the first could no longer be cancelled. The `id` is free again once its response is
  sent. A handler that catches the cancellation and returns sends no response, and adds no reply
  to its batch (#270).
- `StdioTransport` and `NetworkTransport` search each received byte for a newline once. Before,
  each read searched the whole unfinished message again, so an 8 MiB message read in 4 KiB pieces
  was searched about 8 GiB in all. A received message longer than `maximumMessageLength` (16 MiB by default)
  on `StdioTransport` or `NetworkTransport` now ends the receive stream with `internalError` instead of being
  buffered however long it grows. That closes the connection: a `Client` fails its pending
  requests with the error, and `NetworkTransport` also cancels its `NWConnection`. Pass
  `maximumMessageLength:` on `NetworkTransport`, `StdioTransport`, or
  `HTTPClientTransport` to raise the default 16 MiB limit or remove it with `Int.max`.
- Concurrent `StdioTransport.send(_:)` calls write their messages one at a time, in the order
  they were called. A send that waited for room in a full pipe let another send write into the
  middle of its message (#263).
- A `StdioTransport.send(_:)` cancelled after writing part of its message finishes the message.
  Before, it stopped mid-line, the next message continued that line, and the peer lost both. If
  the peer stops reading but keeps the pipe open, only `disconnect()` ends such a send. A send
  cancelled while it waits for an earlier send or for room in the pipe, before it writes
  anything, throws `CancellationError`, also when it was handed its turn as it was cancelled.
- `NetworkTransport` no longer sends heartbeats, and skips incoming heartbeats from 0.12 peers
  where a message would start instead of in the first bytes of each read. Before, a message that
  arrived in the same read after a heartbeat was dropped, a heartbeat at the end of a read or
  split across two reads left its bytes at the start of the next message, and a read that started
  at U+1F493 inside a message was discarded.
- `NetworkTransport.connect()` retries (when reconnection is enabled) on a fresh connection to
  the same endpoint instead of restarting the cancelled `NWConnection`, which reported no further
  state, so a retry never completed. `connectTimeout` (30 seconds by default) bounds
  `connect()` and reconnections while `.waiting` connections wait without consuming retry
  attempts. `disconnect()` stops a `connect()` in progress and releases its connection, and
  `connect()` after `disconnect()` throws `connectionClosed` (create a new transport to reconnect).
  A second `connect()` while one is in progress throws `alreadyConnected` instead of replacing the
  first one's connection.
- Disconnected `InMemoryTransport` pairs clear their peer references so both actors deallocate
  instead of leaking in a retain cycle.
- Wire-controlled integers that exceed `Int` bounds on 32-bit platforms saturate instead of
  trapping.
- `Server` drains queued `start()` and `stop()` calls in FIFO order, clears `connection` when
  `start()` fails without a concurrent `stop()`, and waits for `stop()` to disconnect before
  settling `waitUntilFinished()`.
- `Icon.Theme` is now an open `RawRepresentable` struct so unrecognized `theme` strings decode
  and round-trip losslessly instead of failing the enclosing listing.
- `Response.init(from:)` reports the failing coding path when `result` or `error` fails to decode
  instead of throwing a generic root `"Invalid response"` error.
- `TaskSnapshot` equality and hashing ignore its internal wire-generation field.
- On Linux, an OAuth authorization code flow without an `OAuthAuthorizationDelegate` no longer
  crashes the process with `SWIFT TASK CONTINUATION MISUSE` after the authorization request.
  The authorization code flow cancelled its session's request once the request had returned, and
  on swift-corelibs-foundation a request cancelled as it finishes completes a second time.
- On Linux, cancelling an `HTTPClientTransport` request no longer crashes the process with
  `Trying to access a behaviour for a task that in not in the registry`. The session that streams
  responses had the configuration's `URLCache`, and swift-corelibs-foundation could fail a task
  cancelled during its cache lookup after the session had let it go; that session now has no
  cache, nor do the sessions the OAuth requests run in. `ServerCard.fetch(from:session:)` on
  Linux therefore no longer answers from the session's cache; `fetch(from:ifNoneMatch:session:)`
  revalidates a card the caller kept.
- From `main` after 0.12.1: `client_secret_basic` percent-encodes the client
  credentials (RFC 6749 §2.3.1, #300); PKCE verifier characters are uniformly distributed (#303);
  `WWW-Authenticate` parameter values unescape every quoted pair, not only `\"` (#305);
  `NetworkTransport` without reconnection cancels its connection when the receive loop gives up,
  so the socket no longer stays in `CLOSE_WAIT`, and finishes the receive stream with
  `connectionClosed` after repeated empty reads (#283); heartbeats are no longer sent (#326);
  `NetworkTransport` clears the connection's state update handler only on the actor's executor,
  which removes a data race (#301); `StdioTransport.disconnect()` waits for
  sends in progress, and `StdioTransport` leaves descriptor blocking flags unchanged (#297).
- The other behavior changes: [docs/migration.md](docs/migration.md#behavior-changes).

### Dependencies

- Added swift-crypto (`4.0.0..<6.0.0`): `requestState` sealing, PKCE and `private_key_jwt`, also
  on Linux.
- Added Yams (`from: "6.0.0"`): the YAML frontmatter of skills (SEP-2640).
- Removed eventsource: `HTTPClientTransport` parses server-sent events itself.
- swift-docc-plugin is required `from: "1.4.0"` instead of its `main` branch, so packages can
  depend on a released version of `MCP`.

### Deprecations

- Roots, sampling and logging, deprecated by the specification (SEP-2577): `Server.requestSampling`,
  `listRoots`, `log(level:logger:data:)`; `Client.withSamplingHandler`, `withRootsHandler`,
  `notifyRootsChanged`, `setLoggingLevel`. `withSamplingHandler` and `withRootsHandler` keep their
  names and signatures; they work on every revision that has them. The server logs a notice the
  first time a client declares `roots` or `sampling`, the client when a server declares `logging`.
- `Sampling.ContextInclusion.thisServer` and `.allServers` (SEP-2596): omit `includeContext`, or
  use `.none`.
- The list, with the migrations:
  [docs/rough_edges.md](docs/rough_edges.md#deprecated-by-the-specification).
