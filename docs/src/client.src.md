# Client features

This guide covers the `Client` actor: connecting at either protocol era, calling server features, answering server requests (roots, sampling, elicitation), multi round-trip requests, notifications and subscriptions, and the errors a client sees. The snippets are compiled and run by `Examples/Tests/ClientSnippetTests.swift` against an in-process server; names such as `workspace`, `cache` and `generate` stand for application code defined next to them in `Examples/Snippets/Client`.

1. [Connecting](#connecting)
1. [Calling tools](#calling-tools)
1. [Prompts, resources and completions](#prompts-resources-and-completions)
1. [Roots](#roots)
1. [Sampling](#sampling)
1. [Elicitation](#elicitation)
1. [Multi round-trip requests](#multi-round-trip-requests)
1. [Tasks](#tasks)
1. [Skills](#skills)
1. [Server Cards](#server-cards)
1. [MCP Apps](#mcp-apps)
1. [Notifications and subscriptions](#notifications-and-subscriptions)
1. [Logging](#logging)
1. [Cancellation and progress](#cancellation-and-progress)
1. [Timeouts and retries](#timeouts-and-retries)
1. [Batching](#batching)
1. [Capabilities and extensions](#capabilities-and-extensions)
1. [Errors](#errors)

## Connecting

`Client(name:version:capabilities:configuration:)` constructs a client with a name and version (use `Client(info:capabilities:configuration:)` with an `Implementation` when you also need `title`, `description`, `websiteURL`, or `icons`). `connect(transport:)` connects the transport, starts the receive loop, opens the protocol connection and returns a `Client.ConnectionInfo` (see [Connection state](#connection-state)). The result is discardable. With the default configuration the client sends `server/discover` and connects at 2026-07-28 when the server serves it, and otherwise falls back to `initialize`.

%include Examples/Snippets/Client/Client.swift connect

`Client.Configuration` can be constructed from presets (`.default`, `.strict`, `.handshake`), an array literal of options (such as `[.automatic, .logLevel(.warning)]`, `[.stateless(version: Version.v2026_07_28)]`, `[.tasks]`, `[.multiRoundTrip(.disabled)]`), or its memberwise initializer:

| Setting | Default | Effect |
|---|---|---|
| `isStrict` | `false` | Check the server's capabilities before sending. See [Strict mode](#strict-mode). |
| `protocolMode` | `.automatic` | How `connect` opens the connection. See [Protocol modes](#protocol-modes). |
| `logLevel` | `nil` | The lowest log level requested in the `_meta` of each 2026-07-28 request. See [Logging](#logging). |
| `discoveryTimeout` | 10 seconds | How long `.automatic` waits for the answer to `server/discover` before it sends `initialize`. `nil` waits indefinitely. Time `HTTPClientTransport` spends authorizing the request, such as a user signing in, does not count. |
| `connectTimeout` | `nil` | Maximum time `connect(transport:)` waits to connect and negotiate before disconnecting and throwing `RequestTimeoutError`. Excludes transport authorization time. See [Timeouts and retries](#timeouts-and-retries). |
| `requestTimeout` | `nil` | Default per-request `RequestTimeout` applied by `perform(_:)` and typed convenience methods. See [Timeouts and retries](#timeouts-and-retries). |
| `retryPolicy` | `.none` | Automatic `RetryPolicy` applied by `perform(_:)` and typed convenience methods (idempotent methods only by default). See [Timeouts and retries](#timeouts-and-retries). |
| `multiRoundTrip` | `.enabled` (10 rounds) | How input-required results are answered. See [Multi round-trip requests](#multi-round-trip-requests). |

Saved configurations keep the 0.12 `strict` JSON key. Prerelease count and context keys use
`maximumConcurrentServerRequests`, `maximumContextInclusion`, `maximumRounds`, and
`maximumInputRequests`. Zero input requests means none allowed; negative input limits clamp to zero
when constructed or mutated and throw on decode. Round and concurrency limits require at least one.
Missing keys take their Swift defaults; invalid present counts or negative
or non-finite millisecond durations throw `DecodingError.dataCorrupted`. The required
`RequestTimeout.durationMs` has no default and throws `keyNotFound` when absent. Value
configurations clamp invalid values when created or mutated; optional timeout `nil` means no limit.

`Client.Configuration.default`, `.strict`, and `.handshake` are presets for common configurations.

### Protocol modes

| Mode | First request | Result |
|---|---|---|
| `.automatic` (default) | `server/discover` at `Version.stateless[0]` (2026-07-28) | 2026-07-28 when the server serves it; otherwise falls back to `initialize`. |
| `.handshake` | `initialize` with `Version.latestHandshake` (2025-11-25), then `notifications/initialized` | The version the server returns, if it is in `Version.handshake`; otherwise an error. |
| `.stateless(version: version)` | `server/discover` at `version` | `version`, or an error. Never retries with another version and never falls back. |

`.automatic` falls back to `initialize` when:

- the `server/discover` result lists no stateless version;
- the server answers -32022 (`unsupportedProtocolVersion`) and its `data.supported` list is empty or contains a handshake version;
- the server answers with any other JSON-RPC error, for example -32601 from a server that predates `server/discover`;
- `HTTPClientTransport` reports HTTP 400, 404 or 405 without a JSON-RPC error for the request: how a server that serves only the handshake refuses a request without a session;
- no answer arrives within `discoveryTimeout`. A late answer is ignored. The timeout starts again when the request's authorization ends.

On -32022, `.automatic` first retries once with the first stateless version in the server's `data.supported` list (servers list versions newest first). `.stateless(version: version)` never retries: it connects at `version` or throws. Other transport errors are rethrown, so the caller can retry: authorization failures, 401 and 403 after the authorization attempts, 408, 429, 5xx, `transportError` and errors that are not `MCPError`, such as a `URLError`. By default other requests and `connect` as a whole have no timeout; set `connectTimeout` and `requestTimeout` to enable them (see [Timeouts and retries](#timeouts-and-retries)).

%include Examples/Snippets/Client/Client.swift connect-automatic

With `.stateless`, a server that does not serve the version makes `connect` throw `unsupportedProtocolVersion(supported:requested:)`:

%include Examples/Snippets/Client/Client.swift connect-stateless

Use `.handshake` for a server that answers `server/discover` incorrectly, or to keep the 2025-11-25 behavior, such as server-to-client requests and session-based HTTP. An SDK server serves both eras by default (`Server.Configuration.protocolVersions` is `Version.stateless + Version.handshake`). See [protocol_versions.md](protocol_versions.md).

### Connection state

After `connect`, `isConnected` is `true` and `connectionInfo` holds a `Client.ConnectionInfo` describing the server (the same value `connect` returns):

| Field | 2025-11-25 | 2026-07-28 |
|---|---|---|
| `protocolVersion` | From the `initialize` result | The version `server/discover` accepted |
| `capabilities` | From the `initialize` result | From the `server/discover` result |
| `serverInfo` | From the `initialize` result | From `_meta["io.modelcontextprotocol/serverInfo"]` of the discover result; `nil` when absent |
| `instructions` | From the `initialize` result | From the `server/discover` result |
| `isStateless` | `false` | `true` |

### What changes at 2026-07-28

When `connectionInfo?.isStateless` is `true`:

- Every request carries `io.modelcontextprotocol/protocolVersion`, `clientCapabilities`, `clientInfo` and, when set, `logLevel` in `_meta`. Keys already present in the request's own `_meta` win.
- `Client` computes the `Mcp-Method`, `Mcp-Name` and `Mcp-Param-*` headers into `TransportSendOptions.headers`, and `HTTPClientTransport` drops the session ID and the GET stream and sends them.
- `ping()` sends `server/discover`, because `ping` does not exist.
- `setLoggingLevel(_:)` stores the level for later requests instead of sending `logging/setLevel`.
- `notifyRootsChanged()` does nothing.
- The server cannot send requests. Roots, sampling and elicitation arrive as input requests (see [Multi round-trip requests](#multi-round-trip-requests)).
- List-changed and resource-updated notifications arrive only on `subscriptions/listen` streams (see [Notifications and subscriptions](#notifications-and-subscriptions)).

### Transports

`connect` accepts any `Transport`. A client usually launches a server and talks to it over stdio, or connects to a Streamable HTTP endpoint:

%include Examples/Snippets/Client/Client.swift transports

`StdioTransport()` without arguments uses the current process's standard input and output. An app on iOS, tvOS, watchOS or visionOS cannot launch a process, so it cannot start a local stdio server. On these platforms, use `HTTPClientTransport` to connect to a remote server. Use an `https` URL: App Transport Security blocks plain `http` to a remote server, unless the app's `Info.plist` adds an exception. Tests use `InMemoryTransport.makePair()`. See [protocol.md](protocol.md) for transports and authorization, and [testing.md](testing.md) for in-memory tests.

### Strict mode

With `isStrict: true`, `listTools`, `callTool`, `listPrompts`, `getPrompt`, `listResources`, `listResourceTemplates`, `readResource`, `subscribeToResource`, `unsubscribeFromResource` (2025-11-25 only), `listSkills`, `getSkill`, `readResourceDirectory`, `setLoggingLevel` and both `complete` methods check `connectionInfo?.capabilities` first. They throw `MCPError.methodNotFound` without sending anything when the capability is missing, for resource subscriptions when `resources.subscribe` isn't `true`, and for directory reads when `skills.directoryRead` isn't `true`; before `connect` the detail is "Server capabilities not initialized". The default configuration sends the request and lets the server answer.

%include Examples/Snippets/Client/Client.swift strict

### Disconnecting

%include Examples/Snippets/Client/Client.swift ping-disconnect

`disconnect()` closes every `subscriptions/listen` stream, fails pending requests with `MCPError.connectionClosed`, stops the receive loop and disconnects the transport. `waitUntilDisconnected()` waits until the current connection ends, returning on `disconnect()` or a clean transport close and throwing any other error from the receive stream.

A connected client must be disconnected. Its receive loop and inbound queue keep it, and its transport, alive until `disconnect()` or until the transport closes the connection; dropping the last reference to the client does not end the connection. A `connect(transport:)` that throws needs no `disconnect()`: it disconnects the transport and stops the receive loop itself.

### Connection errors

| Error | Cause |
|---|---|
| `unsupportedProtocolVersion` (-32022) | `.stateless(version: version)` and the server does not serve `version`. `data.supported` lists what it serves. |
| `internalError("Server's protocol version is not supported: <version>")` | The server answered `initialize` with a version that is not in `Version.handshake`, with `.handshake` or after the `.automatic` fallback. The client does not send `notifications/initialized` and disconnects. |
| `notConnected` | A method was called before `connect` or after `disconnect`. |
| `transportError`, `connectionClosed`, `internalError` of an HTTP status | The transport failed. `.automatic` rethrows the error of `server/discover` unless it is an HTTP 400, 404 or 405 refusal. |

## Calling tools

`listTools(cursor:)` returns one page of tools, a `ListTools.Result`: its `tools`, and the `nextCursor` for the next page.

%include Examples/Snippets/Client/Tools.swift list-tools

`callTool(name:arguments:meta:)` returns the `CallTool.Result`: `content`, `structuredContent`, `isError` and `meta`. `submitToolCall(name:arguments:meta:)` returns `.completed(result)` or `.task(handle)` when you want to follow a server task explicitly, and `startToolCall(name:arguments:meta:)` returns at once with a `RequestHandle`, for cancellation; see [Cancellation and progress](#cancellation-and-progress).

%include Examples/Snippets/Client/Tools.swift call-tool

When `isError` is `true`, the tool ran and failed; the content describes the failure for the model. A protocol failure, such as an unknown tool or invalid arguments, is thrown as an `MCPError` with the code the server chose.

### Structured content

A tool with an `outputSchema` returns `structuredContent` as well:

%include Examples/Snippets/Client/Tools.swift call-structured

Strings in `structuredContent`, in other `Value` fields of a result and in the `data` of an `MCPError` from the server arrive as sent, `data:` URLs included.

### Header parameters

At 2026-07-28 over Streamable HTTP, a tool can ask for some arguments to be mirrored into HTTP headers (SEP-2243), so that gateways can route without parsing the body. The input schema marks the argument with `"x-mcp-header": "<Name>"`. The client handles this itself:

- On every `tools/list` result at 2026-07-28, it records the annotated arguments of each tool. A first page (no cursor) replaces what earlier listings recorded; `connect` and `disconnect` clear them.
- On `tools/call` through `HTTPClientTransport`, or a custom transport that sends `options.headers` of `send(_:options:)`, it sends `Mcp-Param-<Name>` for each annotated argument that is present and not null. Strings are sent as-is, booleans as `true`/`false`, integers in decimal. A value that is empty, is not printable ASCII, has a leading or trailing space, or looks like an encoded value is sent as `=?base64?<Base64 of UTF-8>?=`.
- It drops a tool with an invalid annotation from the `tools/list` result and logs a warning. An annotation is invalid when its value is empty or not a string, is not an HTTP token, or repeats another name of the tool case-insensitively, when the property type is not `string`, `integer` or `boolean`, or when the tool has more than 64 annotations or places an `x-mcp-header` annotation more than 32 `properties` deep (deeper unannotated `properties` stay valid). The warning names the property path, not the annotation.

`Tool.headerParameters()` returns the parsed annotations:

%include Examples/Snippets/Client/Tools.swift header-parameters

Annotations are read only on properties reachable through `properties` from the schema root; `$ref` is not followed. At 2025-11-25 no headers are sent and no tools are dropped.

Errors:

- `headerMismatch` (-32020): the server found a missing or different `Mcp-Param-*` header. The usual cause is calling a tool the client has not listed on this connection, so it has no recorded annotations. Call `listTools()` before calling tools with annotated arguments.
- `Tool.headerParameters()` throws `Tool.HeaderParameter.AnnotationError` for an invalid annotation. At 2025-11-25 such tools are not dropped, so expect the error there.

### Tools in a Foundation Models session

On macOS 26, iOS 26, visionOS 26 and watchOS 27 and later, `listLanguageModelTools(approval:)` gives the server's tools to a [Foundation Models](https://developer.apple.com/documentation/foundationmodels) `LanguageModelSession` (note that `SystemLanguageModel` itself is unavailable on watchOS). The bridge is unavailable on tvOS, and compiles out where the framework does not exist. In a file that imports both modules, `Tool` and `Prompt` collide: write `MCP.Tool` / `FoundationModels.Tool` and `MCP.Prompt` / `FoundationModels.Prompt`.

%include Examples/Snippets/Client/FoundationModels.swift language-model-tools

`listLanguageModelTools(approval:)` lists every page of tools (stopping on an empty or repeated cursor, or after 100 pages) and wraps each in a `Client.LanguageModelTool`:

- Tools for views only (MCP Apps, `isVisibleToModel == false`) are left out, and `LanguageModelTool.init` rejects them if called directly.
- A tool whose input schema cannot be converted is left out, with a warning in the log. The method throws only when the tools cannot be listed.
- Pass an `approval` closure to confirm model-initiated calls with the user or host policy (inspecting `tool.annotations` such as `destructiveHint` and `openWorldHint`) before `tools/call` is sent, especially when connecting to untrusted servers. Returning `false` reports to the model that the call was not approved.
- When the model calls an approved tool, omitted properties that the schema marks as both `required` and nullable are filled with `null`, `tools/call` is sent, and the result is returned as text: the text blocks and text resources, or the JSON of `structuredContent` when there are none, and a line such as `[image: image/png]` for other content. A result with `isError` is prefixed with `"Error: "` so the model can see that the call failed and correct it. A protocol or transport error is thrown, and the session reports it as a `LanguageModelSession.ToolCallError`.

`GenerationSchema(jsonSchema:name:)` converts the input schema. A generation schema cannot express all of JSON Schema, so the conversion loosens constraints it cannot represent rather than narrowing them, and the model may generate a value the server then refuses:

| JSON Schema | In the generation schema |
| --- | --- |
| `properties`, `required`, `description` | Kept, in the deduplicated order of `x-order` when present. A property that is not required, or that may be `null`, is optional (and backfilled as `null` when required and omitted). |
| `enum` and `const` of strings, `minimum`, `maximum`, `minItems`, `maxItems` | Kept within safe generation bounds (`±(2^53 - 1)` for integers, `±9e18` for numbers, `maxItems <= 10,000`; larger upper bounds are dropped). Exclusive bounds of integers move by one; those of numbers are kept as inclusive. `items: false` caps the array at `prefixItems.count` (or `0`). |
| `anyOf`, `oneOf`, a list of types | A choice, merging any sibling object `properties`, `required` and `x-order`. `null` among them makes the property optional. |
| Local JSON Pointer `$ref` (`#` or `#/...`); `allOf` with one schema | Followed. |
| A non-root map (an object without `properties`, unless `additionalProperties` is `false`), a subschema with no typing keyword, `true` | Any non-null JSON value. An empty or `additionalProperties: true` root object becomes an object with no properties. |
| `pattern`, `format`, `minLength`, `maxLength`, `not`, `if`/`then`/`else`, and other keywords | Ignored (`pattern` is dropped because ECMA-262 anchors and character classes fail guided generation across the session). |

It throws `GenerationSchema.JSONSchemaError`, with the JSON Pointer of the subschema, when the root, or a choice of a root `anyOf` or `oneOf` (nested choices included), does not resolve to an object or is a schema-valued map (or requires `minProperties > 0` without `properties`), when the schema exceeds nesting (32) or size (1,024 subschemas, 16,384 keyword-list entries, or 4,096 unique `$ref` resolutions) limits, or when a subschema is `false`, is malformed, has `allOf` without exactly one schema, has an unknown `type`, accepts only `null`, has contradictory bounds (`minimum > maximum` or `minItems > maxItems`) or `minItems > 1,000`, has a recursive reference cycle that does not cross both a named object or multi-branch choice definition and an object property or array items boundary, or has a `$ref` outside the document. To fail instead of leaving a tool out, create each `Client.LanguageModelTool` yourself:

%include Examples/Snippets/Client/FoundationModels.swift language-model-tool-strict

## Prompts, resources and completions

Prompts: `listPrompts(cursor:)` and `getPrompt(name:arguments:)`. Prompt arguments are strings.

%include Examples/Snippets/Client/Tools.swift prompts

Resources: `listResources(cursor:)`, `listResourceTemplates(cursor:)` and `readResource(uri:)`. A `Resource.Content` holds a `body`: `.text(String)` or `.blob(Data)`, decoded from base64. An item with neither `text` nor `blob`, with both, or with a `blob` that is not base64 fails the read with `ResultDecodingError`; whitespace and missing `=` padding in base64 are accepted, as in image and audio `data`.

%include Examples/Snippets/Client/Tools.swift resources

Completions: `complete(promptName:argumentName:argumentValue:resolvedArguments:)` and `complete(resourceURI:argumentName:argumentValue:resolvedArguments:)` return a `Complete.Result`, whose `completion` has up to 100 `values`, `hasMore`, and an optional `total`. `resolvedArguments` passes arguments already resolved.

%include Examples/Snippets/Client/Tools.swift completions

Differences between eras:

- `getPrompt` and `readResource`, like `callTool`, may receive input-required results at 2026-07-28. The loop answers them (see [Multi round-trip requests](#multi-round-trip-requests)).
- At 2026-07-28, list results and `resources/read` may carry cache hints, `timeToLive` and `cacheScope` (SEP-2549), on the results these methods return.

Errors:

- `resourceNotFound(uri:message:)` (-32602 with `data.uri`, SEP-2164): no resource at the URI. An older server's -32002 with `data.uri` decodes to the same case.
- `methodNotFound` (-32601): in strict mode, the server did not declare `prompts`, `resources` or `completions`; otherwise, the server has no handler.

## Roots

Roots, sampling and logging are deprecated by the specification (SEP-2577). They work on every revision that has them; see [Deprecated by the specification](rough_edges.md#deprecated-by-the-specification).

Roots tell the server which directories or files the user made available. Declare the `roots` capability and register a handler that returns the current list. The SDK does not infer capabilities from handlers.

%include Examples/Snippets/Client/Features.swift roots

How the request reaches the handler:

| | 2025-11-25 | 2026-07-28 |
|---|---|---|
| Server asks | Sends `roots/list` to the client | Returns an input-required result with a `roots/list` input request |
| Client answers | The handler's result is the response | The loop calls the same handler and retries the request |
| `notifyRootsChanged()` | Sends `notifications/roots/list_changed` | Does nothing; the server reads roots per request |

The SDK supports roots, sampling and logging at both eras.

Errors:

- No handler at 2025-11-25: the client answers -32601 "Unknown method: roots/list".
- No handler at 2026-07-28: the loop throws `methodNotFound("No handler registered for roots/list")` and does not retry.
- Capability not declared at 2026-07-28: an SDK server answers `missingRequiredClientCapabilities` (-32021).

## Sampling

Sampling lets the server ask the client's model for a completion. Declare `sampling` and register `withSamplingHandler`. The parameters carry `messages`, `systemPrompt`, `maxTokens`, `modelPreferences`, `includeContext`, `temperature`, `stopSequences`, `tools`, `toolChoice` and `metadata`. The result names the model, the stop reason, the role and the content.

%include Examples/Snippets/Client/Features.swift sampling

The specification expects the client to let the user review the request and the completion. The SDK leaves that to the handler.

`Client.Capabilities.Sampling` has `tools` and `context` sub-capabilities (SEP-1577). A client that declares `tools` handles `tools`, `toolChoice` and the `.toolUse` and `.toolResult` content blocks in its handler. When the model calls tools, the handler returns one `.toolUse` block for each call, with the stop reason `.toolUse`. The server runs the tools and sends a new request with their results.

The client checks each sampling request before the handler runs. It answers with -32602, and the handler does not run, when:

- The request has `tools` or `toolChoice`, and `capabilities` has no `sampling.tools`.
- The messages break the rules for tools. Tool uses are in assistant messages, tool results in user messages. A message with tool results holds only tool results. Each tool use has a result in the next message, which is a user message. Each tool result answers a tool use in the message before it.

At 2026-07-28 the call that received the input request fails with that error. The client does not refuse an `includeContext` it did not declare `context` for: it can ignore the field.

`Configuration.maximumContextInclusion` caps `includeContext`. When a server asks for a higher level, the client lowers it to the cap before the handler runs, at both eras. The default is `.none`, so a handler never sees a request to share context from other MCP servers unless the app raises the cap. A request without `includeContext` is not changed.

The two eras differ as for [Roots](#roots): `sampling/createMessage` from the server at 2025-11-25, a `sampling/createMessage` input request at 2026-07-28, the same handler for both. The errors are the same, with `sampling/createMessage` as the method.

## Elicitation

Elicitation lets the server ask the user for input. There are two modes:

- Form: the server sends a message and a flat JSON Schema (`Elicitation.RequestedSchema`). The client shows a form and returns the content.
- URL: the server sends a URL for the user to open, for example a sign-in page. The client asks for consent and opens it. The content never passes through the client.

Declare elicitation modes using array-literal capability descriptors: `[.elicitation]` enables form mode only, `[.elicitation(form: true, url: true)]` enables both modes, and `[.elicitation(url: true)]` enables URL mode only (note that `form:` and `url:` both default to `false` on `.elicitation(form:url:)`). When constructing `Client.Capabilities.Elicitation()` directly, form mode is enabled by default; when a peer sends an empty `elicitation` object on the wire, it decodes as form only.

The client rejects undeclared form or URL modes with `MCPError.invalidParams` (-32602) before invoking the handler, for both server requests and input requests. Without an `elicitation` capability, every mode is rejected, including unknown modes. When `elicitation` is declared, unknown modes pass through to the handler.

%include Examples/Snippets/Client/Features.swift elicitation

The result's `action` is `.accept`, `.decline` or `.cancel`, with static result factories `.accept`, `.accept(_:)`, `.decline`, and `.cancel`. Only a form `.accept` carries `content`. The handler registered with `setElicitationHandler(_:)` (or `setHandler(for:_:)`) receives a `Client.HandlerContext` as its second parameter, with the request's `origin` (`.request`, `.inputRequest` or `.taskInput`), `requestID`, `method`, `protocolVersion`, `profile`, `serverCapabilities`, `serverInfo`, and `meta`. The two eras differ as for [Roots](#roots).

### Form fields

`requestedSchema.properties` maps each field name to a JSON Schema fragment. The SDK keeps each fragment as a `Value` and passes it through unchanged. `requiredProperties` lists the fields the user must fill in. A form is a flat object: its fields are the primitive kinds below, not nested objects or arrays of objects.

| Field | Schema fragment | Answer in `content` |
| --- | --- | --- |
| Text | `{"type": "string"}`, with optional `minLength`, `maxLength`, `pattern`, and a `format` of `email`, `uri`, `date` or `date-time` | A string |
| Number | `{"type": "number"}` or `{"type": "integer"}`, with optional `minimum` and `maximum` | A number |
| Yes or no | `{"type": "boolean"}` | A boolean |
| One choice | `{"type": "string", "enum": [...]}`, or `"oneOf": [{"const": ..., "title": ...}]` to give each value a title | One of the values |
| Several choices | `{"type": "array", "items": {"type": "string", "enum": [...]}}`, or `"items": {"anyOf": [{"const": ..., "title": ...}]}` for titles, with optional `minItems` and `maxItems` | An array of values |

Any field can also have a `title` and a `description`.

**Default values.** Any field can carry a `default`. The specification asks a client that supports defaults to pre-populate the form with them. The SDK has no form UI and never fills in an answer for you, so your handler returns the complete `content`. Read `requestedSchema.defaultValues` to extract each field's valid default (`string`, `number`, `boolean`, or `string[]`), let the user override any fields, and return the merged result:

%include Examples/Snippets/Client/Features.swift elicitation-defaults

**Enum values.** A choice lists its options in `enum` (plain values), or in `oneOf` as `const` and `title` pairs (values with display titles). A server can still send the deprecated `enumNames` array, which holds the titles for `enum`. The answer for a choice is the value, not its title. For several choices, the answer is an array of values, and the options are listed under `items`; the snippet reads both shapes. The titles of the deprecated `enumNames` go by position, so a title that is not a string leaves the other titles on their own values.

%include Examples/Snippets/Client/Features.swift elicitation-choices

**Validation.** The SDK does not validate a schema, and it does not check an answer against it, on the client or the server. The specification says a client SHOULD validate responses against the schema and a server SHOULD validate what it receives. Check the user's input in your form against `minLength`, `maximum`, the enum values and the other bounds before you return it. The server checks again ([Form fields](server.md#form-fields) in the server guide).

### URL elicitation required

On 2025-11-25 connections, a server can refuse a request until the user completes URL elicitations. It answers with -32042 and `data.elicitations`. The SDK decodes it as `urlElicitationRequired` only when `data` contains an `elicitations` array and no other fields, and every item has `mode: "url"` and only the wire fields `URLElicitationInfo` decodes (`mode`, `elicitationId`, `url`, `message`). Otherwise, including missing fields or extra fields such as `_meta` or `task`, it decodes as `serverError` so the data remains available. Match `code` to handle both cases. The SDK neither opens the URLs nor retries.

%include Examples/Snippets/Client/Features.swift url-elicitation-required

The server may send `notifications/elicitation/complete` with the `elicitationId` when the out-of-band flow ends. Retry the original request then, or when the user says they are done.

Errors:

- `missingRequiredClientCapabilities` (-32021) at 2026-07-28: an SDK server refuses to send input requests requiring an undeclared elicitation mode or an absent `elicitation` capability.
- `invalidParams` (-32602): the client receives a request or input request for an undeclared form or URL mode, or for any mode when `elicitation` is absent; the handler is not called.
- No handler: as for [Roots](#roots), with `elicitation/create` as the method.

## Multi round-trip requests

At 2026-07-28 a server cannot send requests (SEP-2322). When `tools/call`, `prompts/get` or `resources/read` needs input, the server returns a result with `resultType: "input_required"`, `inputRequests` and an opaque `requestState`. `inputRequests` maps keys chosen by the server to `elicitation/create`, `sampling/createMessage` or `roots/list` requests. The client fulfills them and sends the request again, with a new JSON-RPC id, the same `_meta`, `inputResponses` under the same keys, and `requestState` echoed unchanged. This repeats until the result is complete.

### Automatic loop

By default `send(_:)`, and so `callTool`, `getPrompt` and `readResource`, run this loop:

- Input requests in one result run concurrently through the handlers registered with `setElicitationHandler(_:)`, `withSamplingHandler` and `withRootsHandler` (or `setHandler(for:_:)`).
- A result with `requestState` and no input requests means the server is not done. The client waits 50 ms before retrying, doubling up to 250 ms, and resets the delay after a round with input requests.
- The loop stops with an error after `maximumRounds` retries, and before any handler runs when a result carries more than `maximumInputRequests` input requests.

The same handlers answer both eras. At 2025-11-25 an SDK server sends the input requests to the client itself, so the client code does not change:

%include Examples/Snippets/Client/MultiRoundTrip.swift mrtr-auto

`Client.Configuration.MultiRoundTripOptions`:

| Field | Default | Effect |
|---|---|---|
| `isEnabled` | `true` | When `false`, `perform(_:)` and `send(_:)` return input-required results, and `callTool`, `getPrompt` and `readResource` throw `invalidRequest("<method> requires input; enable Configuration.multiRoundTrip or use send(_:)")`. |
| `maximumRounds` | `10` | The most retries before `internalError("<method>: the server asked for input more than <n> times")`. |
| `maximumInputRequests` | `16` | The most input requests in one result; more fail the call with `internalError("<method>: the server asked for <n> inputs at once, more than <max>")` before any handler runs. |

### Manual loop

With the loop disabled, inspect `inputRequirement`, fulfill any requests and retry:

%include Examples/Snippets/Client/MultiRoundTrip.swift mrtr-manual

Keep the method, name and arguments unchanged between rounds. An SDK server seals `requestState` with AES-GCM and binds it to the method and arguments; a changed, tampered or expired state (the default lifetime is 600 seconds) is rejected with -32602 "Invalid or expired requestState". At 2025-11-25 an SDK server sends its input requests to the client itself before replying, so the manual loop never sees an input-required result; register the handlers for that case.

### Cancelling a round trip

`cancelRequest(_:reason:)` with the `id` of the first request cancels the round in flight and stops the loop: running elicitation, sampling and roots handlers are cancelled, a wait between state-only rounds ends, and no further round is sent. Between rounds, nothing is sent to the server. The exchange is registered when `send(_:)` returns, so a cancellation right after it is not lost. `disconnect()` stops every exchange the same way. See [Cancellation and progress](#cancellation-and-progress).

### Round-trip errors

| Error | Cause |
|---|---|
| `methodNotFound` "No handler registered for `<method>`" | An input request has no handler. Thrown by the client; the request is not retried. |
| `missingRequiredClientCapabilities` (-32021) | The client did not declare the capability an input request needs. `data.requiredCapabilities` lists it. |
| `invalidParams` (-32602) "Invalid or expired requestState" | `requestState` was changed, or the server no longer accepts it. |
| `internalError` (-32603) | A server handler returned both content and input requests, `maximumRounds` was exceeded, or a result carried more than `maximumInputRequests` input requests. From an SDK server at 2025-11-25: a client handler failed one of the server's input requests. |
| `invalidRequest` (-32600) "... requires input ..." | The loop is disabled and a convenience method got an input-required result. |

## Tasks

A server may run a tool call as a task: it answers at once with a task, and the result comes later. Opt in with `.tasks` (or `.tasks(...)`) in `Client.Configuration`; `tasks` is `nil` by default.

%include Examples/Snippets/Client/Tasks.swift client-tasks

- At 2026-07-28 the client declares the `io.modelcontextprotocol/tasks` extension in each request, and the server decides which calls become tasks. Without `tasks`, a server runs the work inline or refuses a tool that requires tasks with -32021.
- At 2025-11-25 the client asks for a task with `task` on `tools/call`, as `augmentation` says: `.whenRequired` (the default) for tools listed with `execution.taskSupport: "required"`, `.whenSupported` also for `"optional"`, `.never` for none. An unknown `taskSupport` counts as `"forbidden"`. It asks only when the server declares `tasks.requests.tools.call` and the client has listed the tool on this connection. `requestedTimeToLive` sets `task.ttl`.

`callTool` returns a task's result as it returns any other: it polls `tasks/get` at the interval the server suggests, kept between `minimumPollInterval` (100 ms; clamped to at least 10 ms at runtime) and `maximumPollInterval` (30 s; clamped up to the effective minimum if smaller), `defaultPollInterval` (1 s) when the server suggests none. A task notification from the server ends a wait early, and a closed connection ends it with the connection's error. The task's input requests go to the handlers registered with `setElicitationHandler(_:)`, `withSamplingHandler` and `withRootsHandler` (or `setHandler(for:_:)`), at both revisions: at 2026-07-28 the client answers `inputRequests` with `tasks/update`, any it has not answered yet; at 2025-11-25 it calls `tasks/result` once the task waits for input or finished, and the server sends its requests on that stream.

| Outcome | `callTool` |
|---|---|
| Completed | Returns the tool's result, which may report `isError` |
| Failed with a protocol error | Throws the `MCPError` |
| Failed with a tool error (2025-11-25) | Returns the `isError` result, from `tasks/result` |
| Cancelled | Throws `TaskCancelledError` |

When a handler throws, or the Swift task that calls `callTool` is cancelled, the client sends `tasks/cancel` and rethrows.

### Following a task

`submitToolCall(name:arguments:meta:)` returns `.completed(result)` when the server runs the call inline or `.task(handle)` when it creates a task. `startToolCall` returns the raw `RequestHandle`, and `client.taskHandle(id:)` reconnects to a task known by its id, for example after a restart:

%include Examples/Snippets/Client/Tasks.swift client-task-handle

| Call | Method | Revisions |
|---|---|---|
| `getTask(id:)`, `TaskHandle.snapshot()` | `tasks/get` | both; at 2026-07-28 the snapshot carries `result`, `error` or `inputRequests` |
| `updateTask(id:inputResponses:)`, `TaskHandle.update(inputResponses:)` | `tasks/update` | 2026-07-28 |
| `cancelTask(id:)`, `TaskHandle.cancel()` | `tasks/cancel` | both; `cancelTask` returns `CancelTask.Result` (whose `task` is the cancelled task at 2025-11-25, `nil` at 2026-07-28) |
| `waitForTaskResult(id:)` | `tasks/result` | 2025-11-25 |
| `listTasks(cursor:)` | `tasks/list` | 2025-11-25, when the server declares `tasks.list` |
| `TaskHandle.result()` | the loop `callTool` runs | both |

To receive `notifications/tasks` at 2026-07-28, name the tasks in `SubscriptionFilter.taskIDs` when you [listen](#listening-by-hand); at 2025-11-25 the server sends `notifications/tasks/status` on its own. Register `addNotificationHandler(for: TaskUpdatedNotification.self)` or `addNotificationHandler(for: TaskStatusNotification.self)` to see them.

## Skills

A server that declares the skills extension (SEP-2640) serves skills: directories of files with a `SKILL.md` that teaches the model a workflow. The client lists them, and loads one when the model needs it:

%include Examples/Snippets/Client/Skills.swift client-skills

| Call | Method | Notes |
|---|---|---|
| `listSkills(cursor:)` | `skills/list` | Entries: the `SKILL.md` URI, the frontmatter, the files with digests and sizes. Page with `nextCursor`. The listing may be empty or partial |
| `getSkill(uri:)` | `skills/get` | Returns `GetSkill.Result` (the `Skill` entry, cache hints, and metadata), listed or not; -32602 for a URI that is not a skill |
| `readResourceDirectory(uri:cursor:)` | `resources/directory/read` | Lists directory entries; in strict mode, requires `directoryRead` |
| `loadSkill(_:options:)`, `loadSkill(uri:options:)` | `resources/read` of `SKILL.md` | Verified; see below |

In strict mode (`Configuration.isStrict`), each throws -32601 without sending a request when the server does not declare the extension (`connectionInfo?.capabilities.skills` is `nil`), or `directoryRead` for directory reads.

`loadSkill` reads the skill's `SKILL.md`, and nothing else, then checks it against the entry: its length against `size`, its SHA-256 against `digest`, and its YAML frontmatter, field by field, against the entry's `frontmatter`. The `LoadedSkill` it returns holds the entry and the verified content. `read(path:)` resolves a path against the skill's root, fetches the file and verifies it the same way; a file the entry does not list, or a path that leaves the skill, is refused without a request. For a dynamic skill, `read(uri:)` refuses a URI outside the root, with an empty, `.` or `..` segment (`%2e%2e` too), an encoded `/`, or an ASCII control character (raw or percent-encoded). `contents(ofDirectory:)` lists a directory from the entry. Nothing is fetched on connection or on listing.

`SkillVerificationError.reason` says what failed: `sizeMismatch`, `digestMismatch`, `frontmatterMismatch`, `unlistedFile`, `invalidEntry` (no valid `resources`, or a manifest without the `SKILL.md`, with a file outside the skill's root, a negative size, an invalid digest, a duplicate file URI, or an ASCII control character in a URI), `dynamicSkill`, `tooLarge` or `unreadable`. A digest or size mismatch can also mean the skill changed since the listing: get the current entry with `getSkill(uri:)` and load again.

| `Client.SkillLoadingOptions` | Default | Effect |
|---|---|---|
| `allowsDynamic` | `false` | Load skills whose `resources` is `dynamic`. Their content has no digests; reads count against 16 MiB |
| `acceptsYAML11Frontmatter` | `false` | Also accept frontmatter that matches when read as YAML 1.1, from a server that used PyYAML |
| `enforcesLimits` | `true` | Refuse skills of more than 512 files or 16 MiB |

The SDK verifies; the host decides. Ask the user before a skill is used, and bind the approval to `Skill.manifestFingerprint`, which changes when any file does. Identify a skill by the server and its URI, never by its name: two servers, or two skills of one server, may share a name. A `SKILL.md` read with plain `readResource(uri:)` is not a loaded skill.

## Server Cards

A Server Card describes a server before the client connects (SEP-2127): its name, version, endpoints and the protocol versions they serve. `ServerCard.fetch(from:session:)` gets one:

%include Examples/Snippets/Client/ServerCards.swift server-card

- The request asks for `application/mcp-server-card+json`. The URL must have a host and be `https`, or `http` on a loopback host, and its host must not be a private or reserved IP address such as `10.0.0.5` or `169.254.169.254`; loopback hosts are allowed for local development. A redirect is followed only to `https`, or from loopback `http` to loopback `http`, and never to a private IP address; any other throws before it is requested. Host names are not resolved, so a name whose address is private is fetched. The body is read up to 1 MiB. A larger card, an answer other than 200, a body that is not a card, and a card that breaks a rule of the format throw `ServerCardError`.
- `fetch(from:ifNoneMatch:session:)` sends the `ETag` of an earlier fetch, and returns `.notModified` when the card did not change. Keep a card for its `Cache-Control` time.
- `ServerCard.url(forEndpoint:)` gives the recommended location, `<endpoint>/server-card`. The SDK does not read AI Catalogs: get the card's URL from the catalog yourself.
- `Remote.url(resolving:)` fills in the `{variable}` placeholders of a remote's URL: from the values you pass, then the variable's `value`, then its `default`. A required variable, or a variable the remote does not declare, without a value throws. Values are percent-encoded except for letters, digits and `-._~`, so a value cannot change the host or add a path or query; a placeholder at the start of the URL, as in `{base}/mcp`, is inserted as given, and the others are encoded even when it is empty. The result can be `http` on any host, since a card may list a plaintext endpoint: the `https` rule of `fetch` covers the card, not its remotes, so check the scheme before you connect when the connection needs TLS.
- A card is advisory: do not use it for security decisions. After connecting, `mismatches(with:)` lists what `server/discover` contradicts: the name, the version, the title, and protocol versions the server does not serve. Prefer the live values.

## MCP Apps

A host that renders the HTML views of MCP Apps (SEP-1865) declares the extension in its capabilities, reads each tool's `ui`, and reads the views with `readAppResource(uri:listing:)`:

%include Examples/Snippets/Client/Apps.swift client-apps

- `capabilities: [.ui]` (or setting `Client.Capabilities.ui = .enabled`) writes `extensions["io.modelcontextprotocol/ui"]` with `text/html;profile=mcp-app`, the only view type of the specification. At 2026-07-28 the client sends it with each request.
- `Tool.ui` reads `_meta.ui`, and the deprecated flat key `_meta["ui/resourceUri"]` when `_meta.ui` has no `resourceUri`; the SDK never writes the flat key.
- Do not give the agent a tool for which `isVisibleToModel` is `false`. When a view calls a tool, refuse a tool for which `isCallableFromApp` is `false`, and every tool of another server.
- `readAppResource(uri:listing:)` throws `AppResourceError` without a request for a URI that does not start with `ui://` in lowercase, and after the read for content that is not an HTML view. The view's metadata is the content item's `_meta.ui` or, when it has none, the `resources/list` entry's. Pass the entry when you have it; otherwise the client reads up to 100 `resources/list` pages to find it.
- `AppResourceContents.contentSecurityPolicy` is the policy for the view's frame: the specification's construction from `csp`, or its restrictive default without `csp`. Origins that could add a directive are dropped. You can make the policy stricter, but do not allow more. `permissions?.policyFeatures` are the features for the frame's `allow` attribute.

The SDK does not render views and does not implement the View-Host bridge (`ui/*` messages).

## Notifications and subscriptions

`addNotificationHandler(for:_:)` registers a handler for one notification type and returns a `NotificationHandlerRegistration` whose `remove()` unregisters it. Several handlers per type are allowed; they run in registration order, and an error thrown by one is logged.

Handlers do not run on the client's receive loop, so they may await requests on the same client. `notifications/progress` handlers run on their own serial queue, separate from all other notification handlers, so a slow unrelated notification handler cannot delay progress delivery or responses waiting for progress. Within each queue, handlers run one at a time in arrival order; a slow one delays later notifications on that queue, so start a `Task` for long work. Notifications wait for their handler in queues without a size limit, so a handler that does not return keeps every later notification on its queue — and, for progress handlers, the responses that wait for their progress — in memory. Responses do not wait for notifications, with one exception: a request with a progress token is answered after the progress notifications for that token that arrived before its response were handled. For a request sent from a progress notification handler the result comes first, and its progress after the handler returns. So a progress notification handler must not await a request with a progress token that was sent outside a progress handler: when its progress notifications are queued behind the handler, its response waits for them and the handler waits forever. Start a `Task` for that wait instead. Log notifications are not ordered with results.

At 2025-11-25 each roots, sampling or elicitation request from the server runs in its own task. At most `Configuration.maximumConcurrentServerRequests` (4) run at once; up to 64 more wait, and further ones are refused with -32603. A request whose id is already in progress is refused with -32600. When the server sends `notifications/cancelled` for one, its task is cancelled, or it is dropped while it waits, and no response is sent; a cancelled handler keeps its place in the limit until it returns. A `ping` from the server is answered at once, outside the limit. At 2026-07-28 the server cannot send requests: the client answers them with -32601; these handlers run in the task of the request that received the input-required result.

Cancelling the task that awaits `RequestHandle.value`, or a convenience method such as `callTool`, cancels the request, as `cancelRequest(_:reason:)` does.

### List changes

The server sends `notifications/tools/list_changed`, `prompts/list_changed` or `resources/list_changed` when a list changes. The notification carries no list: fetch it again.

%include Examples/Snippets/Client/Notifications.swift list-changed

Prompts and resources use `PromptListChangedNotification` and `ResourceListChangedNotification` the same way:

%include Examples/Snippets/Client/Notifications.swift prompt-and-resource-list-changed

| | 2025-11-25 | 2026-07-28 |
|---|---|---|
| Delivery | On the connection | Only on `subscriptions/listen` streams |
| Client action | None | Opens a background stream automatically |

At 2026-07-28 the client keeps one background listen stream for the list kinds that have a handler and that the server declares with `listChanged`, and for the URIs passed to `subscribeToResource(uri:)`. It opens or replaces the stream after `connect`, when a list-changed handler is registered or removed, and on subscribe and unsubscribe. A replacement is opened first and the old stream closes once the new one is acknowledged. Until it ends, notifications on the old stream are still delivered when the client wants them (a list kind with a handler, a subscribed URI), so a notification sent during the replacement may arrive twice; both kinds only signal that something should be fetched again. When the replacement cannot be opened, the old stream stays open and the client retries. A stream that ends, for example on a network error or when the server ends it with its result as it does on `stop()`, is reopened after 1 second, then after delays that double up to 60 seconds. The delay is reset only when a stream ends after staying open for at least 60 seconds, so a server that acknowledges each stream and drops or closes it at once is not asked again every second. A failed reopen keeps the subscribed resources, and the client keeps retrying. Listen POSTs have an idle timeout of at least one hour (preserving larger finite `timeoutIntervalForRequest` values).

### Listening by hand

`listen(for:)` opens a `subscriptions/listen` stream (SEP-2575) and returns once the server acknowledges it with `notifications/subscriptions/acknowledged`:

%include Examples/Snippets/Client/Notifications.swift listen

- `Subscription.notifications` is the filter the server honored. An SDK server honors list kinds whose `listChanged` it declared, and resource URIs when it declared `resources.subscribe`.
- Notifications on the stream go to the `addNotificationHandler(for:_:)` handlers. Each carries the stream's id in `_meta["io.modelcontextprotocol/subscriptionId"]` (`message.meta?.subscriptionID`), which equals `Subscription.id`.
- `cancel()` closes the stream: over `HTTPClientTransport` it closes the HTTP response stream; on other transports it sends `notifications/cancelled`.
- `waitUntilFinished()` returns when the server ends the stream and throws when it fails or is cancelled.
- At 2025-11-25 `listen` throws `invalidRequest` (-32600).

### Resource subscriptions

`subscribeToResource(uri:)` asks for `notifications/resources/updated` when a resource changes:

%include Examples/Snippets/Client/Notifications.swift subscribe-resource

| | 2025-11-25 | 2026-07-28 |
|---|---|---|
| `subscribeToResource(uri:)` | Sends `resources/subscribe` on every call, also for a subscribed URI | Adds the URI to the background listen stream and waits for the acknowledgement of a stream that names it; does nothing if the URI is already subscribed |
| `unsubscribeFromResource(uri:)` | Sends `resources/unsubscribe` on every call, also for a URI that is not subscribed | Replaces the stream with one without the URI; updates may arrive until the replacement is acknowledged; does nothing if the URI is not subscribed |
| `subscribedResourceURIs` | The URIs whose `resources/subscribe` succeeded and that were not unsubscribed; a failed `resources/unsubscribe` keeps its URI | The subscribed URIs the open stream serves |

At 2026-07-28, `subscribeToResource` throws `invalidRequest("The server does not send updates for <uri>")` when the server's acknowledgement omits the URI, and the error that kept the stream from opening otherwise. When the server ends the stream, `subscribedResourceURIs` is empty until the client reopens it after the backoff delay; subscribing again reopens it at once. When the stream fails, the subscriptions are kept and the client reopens the stream for them; only a `subscribeToResource` call still waiting for its acknowledgement fails when that reopening fails. Cancelling the task that waits in `subscribeToResource` ends the call with `CancellationError` and drops the URI again when that call added it. After `disconnect()`, `subscribeToResource` throws.

## Logging

Servers with the `logging` capability send `notifications/message`. Register a handler for `LogMessageNotification` and choose the lowest level with `setLoggingLevel(_:)`:

%include Examples/Snippets/Client/Notifications.swift logging

| | 2025-11-25 | 2026-07-28 |
|---|---|---|
| `setLoggingLevel(_:)` | Sends `logging/setLevel` | Sets `Client.logLevel`; later requests carry it in `_meta` |
| Default | The server decides | `Configuration.logLevel` is `nil`: an SDK server sends no log notifications |

At 2026-07-28 log notifications belong to the request that caused them. Set `logLevel` in the configuration to receive them from the first request on; `Client.logLevel` starts with it. `setLoggingLevel` requires the `logging` capability in strict mode.

## Cancellation and progress

### Cancellation

`perform(_:)` sends a request and awaits its response directly. `send(_:)` and `startToolCall(name:arguments:meta:)` return a `RequestHandle` with `id`, `progress`, `cancel(reason:)`, and the result (`value`). `handle.cancel(reason:)` or `cancelRequest(_:reason:)` cancels the request:

%include Examples/Snippets/Client/Notifications.swift cancel

- The pending `value` throws `CancellationError`, and a response that arrives later is ignored.
- The client sends `notifications/cancelled` with the id and reason. At 2026-07-28 over `HTTPClientTransport` it closes the request's HTTP stream instead, which cancels the request on the server.
- Cancellation is advisory: the server may have finished already.
- In a multi round-trip exchange, pass the first `id`; the client cancels the current round.
- The request is registered before `send` returns, so `cancelRequest` always ends `value`. A request cancelled before the transport sent it is not sent, and no notification is sent for it. The notification never overtakes its request.

A `notifications/cancelled` from the server stops the handler of the server-to-client request with that id. When there is no such request, it ends the matching pending request with `CancellationError`.

### Progress

To receive progress for a request, put a progress token in its `_meta` and either iterate `handle.progress` on the `RequestHandle` or register a handler for `ProgressNotification`:

%include Examples/Snippets/Client/Notifications.swift progress

`ProgressToken` is a string or an integer; `ProgressToken.random` makes a UUID string. Each notification carries `progress`, an optional `total` and an optional `message`. The handler receives the notifications of every request, so compare the token. Progress works the same at both eras; at 2026-07-28 over HTTP the notifications arrive on the request's response stream.

## Timeouts and retries

`NetworkTransport.connect()` and `send(_:options:)` wrap network failures in
`MCPError.transportError`, while `HTTPClientTransport` wraps HTTP status, endpoint validation,
authorizer and request-modifier failures but leaves URLSession's `URLError` unwrapped;
`CancellationError` and existing NetworkTransport `MCPError` values pass through unchanged.

Timeouts and retries are opt-in: `Client.Configuration.connectTimeout` and `requestTimeout` default to `nil`, and `retryPolicy` defaults to `.none`.

%include Examples/Snippets/Client/Notifications.swift timeouts-and-retries

- **`connectTimeout`**: bounds `connect(transport:)` (transport connect plus `server/discover` / `initialize`). When exceeded, `connect` disconnects the transport cleanly and throws `RequestTimeoutError(method: "connect", timeout:)`. Time `HTTPClientTransport` spends authorizing a request (such as an interactive OAuth sign-in) is excluded via `Transport.authorizationDuration(of:since:)` (with `Transport.authorizationEnd(of:)` as a fallback for custom transports).
- **`requestTimeout`**: applied per attempt by `perform(_:)` and typed convenience methods (`listTools`, `callTool`, `readResource`, etc.), except blocking `tasks/result` waits in `waitForTaskResult(id:)`, `subscriptions/listen` waits in `listen(for:)`, and stateless `2026-07-28` `subscribeToResource(uri:)` waits. Time `HTTPClientTransport` spends authorizing a request and time spent running local client input handlers during multi-round-trip exchanges (user elicitation, local sampling, or roots) do not count against `requestTimeout` (while cancelling the calling task still cancels immediately and throws `CancellationError`). When a request times out, the client sends `notifications/cancelled` at handshake revisions (or closes the request's HTTP response stream at 2026-07-28, falling back to `notifications/cancelled` if the transport cannot abandon the request) and throws `RequestTimeoutError`. Setting `resetsOnProgress: true` resets the inactivity deadline whenever `notifications/progress` arrives for the request without consuming `RequestHandle.progress`, bounded by `maximumTotalDuration` if set; prefer `RequestTimeout.resettingOnProgress(_:maximumTotalDuration:)` (which caps total wait time at 300 seconds by default), because leaving `maximumTotalDuration` as `nil` allows a server emitting periodic progress notifications to keep a request open indefinitely. Progress resets only take effect when the request includes a `progressToken` in `_meta` (requests without one, such as `listTools()`, do not receive progress notifications).
- **`retryPolicy`**: retries transient failures (`RequestTimeoutError`, HTTP `408`/`429`/`502`/`503`/`504`, transient `URLError` and POSIX `EAGAIN`/`EINTR`/`ETIMEDOUT`) with exponential backoff, optional full jitter, and RFC 9110 `Retry-After` handling (delay-seconds and RFC 9110 `HTTP-date`, capped by `maximumDelay`). Each retry uses a fresh JSON-RPC request ID. By default only idempotent methods (`ping`, `server/discover`, `tools/list`, `resources/list`, `resources/templates/list`, `resources/read`, `prompts/list`, `prompts/get`, `completion/complete`, `skills/list`, `skills/get`, `resources/directory/read`, `tasks/get`, `tasks/list`) are auto-retried; for `resources/read` and `prompts/get`, requests that already carry `inputResponses` or `requestState` and multi-round-trip exchanges that have entered an input-required round (Round 2+) are not auto-retried unless `retriesNonIdempotentMethods: true` (normal Round 1 failures remain auto-retried). Set `retriesNonIdempotentMethods: true` or use `Client.withRetry` to retry side-effecting methods such as `tools/call`.
- **Per-call helpers**: await a `RequestHandle` with `handle.value(timeout:)` (accepting either `RequestTimeout` or `Duration`), or wrap arbitrary async work with `Client.withTimeout(_:operation:)` and `Client.withRetry(policy:shouldRetry:operation:)`. Cancelling the calling task always throws `CancellationError`, never `RequestTimeoutError`, and `CancellationError` is never retried.

%include Examples/Snippets/Client/Notifications.swift per-call-timeout-retry

## Batching

`withBatch(isolation:body:)` sends several requests as one JSON-RPC array and returns the value of its closure. `Batch.add(_:)` returns a `RequestHandle` for each result; the batch is sent when the closure returns. The closure runs on the caller's actor, so it can also assign to local variables. Await each handle's `value` after `withBatch` returns: nothing is sent while the closure runs.

%include Examples/Snippets/Client/Notifications.swift batch

JSON-RPC batching is part of MCP 2025-03-26 only; 2025-06-18 removed it. Use it only with peers that accept batches: an SDK `Server` on a stream transport (stdio, network, in-memory) does, but the SDK's HTTP server transports answer a JSON array with HTTP 400. Each request gets what `send(_:)` adds: the 2026-07-28 `_meta` envelope, the header parameters and the multi round-trip loop. On a stateless connection the requests are sent one by one, because each 2026-07-28 request carries its own HTTP headers. A request cancelled with `cancelRequest(_:reason:)` before the batch is sent is left out. When the closure throws, the requests it added fail with the same error and nothing is sent.

`withBatch` throws `MCPError.notConnected` when not connected. An empty batch sends nothing. A `Batch` is valid only while the closure runs: `add(_:)` throws `MCPError.requestFinished` after `withBatch` returns.

## Capabilities and extensions

`Client.Capabilities` declares what the client supports:

| Field | Declares |
|---|---|
| `roots` (`listChanged`) | A roots handler, and whether the client sends `notifications/roots/list_changed` |
| `sampling` (`tools`, `context`) | A sampling handler, and support for tool use and context inclusion |
| `elicitation` (`form`, `url`) | An elicitation handler and its modes |
| `experimental` | Non-standard features, as JSON values |
| `extensions` | Protocol extensions keyed by identifier, with extension-defined settings (SEP-2133) |

Declare a capability for each handler you register; nothing is inferred. `info` and `configuration` are `nonisolated` constants set in the initializer; `capabilities` is actor-isolated `private(set)` (read with `await` from outside `Client`).

%include Examples/Snippets/Client/Notifications.swift capabilities

| | 2025-11-25 | 2026-07-28 |
|---|---|---|
| Sent | Once, in `initialize` | In `_meta["io.modelcontextprotocol/clientCapabilities"]` of every request |
| Checked by an SDK server | In strict mode, before it sends a request to the client | On every input-required result; -32021 when a capability is missing |

The server's capabilities and extensions are in `connectionInfo?.capabilities` after `connect`.

## Errors

Requests throw `MCPError` for protocol errors, `CancellationError` for cancelled requests, `RequestTimeoutError` when a configured or per-call timeout expires, and other errors from the transport or from decoding. `MCPError.code` and `MCPError.data` are the JSON-RPC `code` and `data` members.

If a peer result does not decode as the expected type, catch `ResultDecodingError`. This is a local decoding error, separate from `MCPError`. It applies to client requests, server-to-client requests, `Client.waitForTaskResult(id:)`, and `TaskHandle.result()`. Its `expectedTypeName`, `rawResult` and `underlyingError` show what failed; its printed description leaves out the raw result. `TaskSnapshot.callToolResult` keeps its optional behavior and returns `nil` for a malformed result. For a direct method request, define a `Method` whose `Result` is `Value` to accept the raw result instead.

%include Examples/Snippets/Client/Notifications.swift errors

| Case | Code | Typical cause for a client |
|---|---|---|
| `parseError` | -32700 | The server could not parse the message. |
| `invalidRequest` | -32600 | Thrown locally by `listen` at 2025-11-25, by `subscribeToResource` for an unhonored URI, and by convenience methods for input-required results with the loop disabled. From a server: a malformed request. |
| `methodNotFound` | -32601 | Strict mode and a missing server capability; a missing input-request handler; a method the server does not have, or removed at 2026-07-28 (`ping`, `logging/setLevel`, `resources/subscribe`). |
| `invalidParams` | -32602 | Invalid arguments; an invalid `requestState`. |
| `internalError` | -32603 | Too many rounds; a server failure. |
| `resourceNotFound(uri:message:)` | -32602 | No resource at the URI (`data.uri`). |
| `headerMismatch` | -32020 | `Mcp-*` headers do not match the body. See [Header parameters](#header-parameters). |
| `missingRequiredClientCapabilities` | -32021 | The request needs capabilities the client did not declare (`data.requiredCapabilities`). |
| `unsupportedProtocolVersion(supported:requested:)` | -32022 | The server does not serve the requested version (`data.supported`). |
| `urlElicitationRequired(message:elicitations:)` | -32042 | Complete the listed URL elicitations, then retry (2025-11-25 only). |
| `serverError(code:message:data:)` | any | Unknown codes, -32000 and -32001 received from a server, -32021 with unreadable capabilities, or -32042 whose data cannot fit the typed case. |
| `notConnected`, `alreadyConnected`, `requestFinished` | -32603 | Local lifecycle errors: calling before `connect` or after `disconnect`, connecting when already connected, or calling `Batch.add(_:)` after `withBatch` returns. |
| `connectionClosed`, `transportError` | -32000, -32001 | Local transport failures (and pending requests when disconnecting); never decoded from the wire. |

See [troubleshooting.md](troubleshooting.md) for causes and fixes.
