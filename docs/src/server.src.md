# Server features

This guide covers the server side of MCP in the Swift SDK: tools, prompts, resources, notifications, multi round-trip requests, caching, completion, logging and the server lifecycle. One `Server` serves clients of both protocol eras: the `initialize` handshake (2025-11-25 and earlier) and stateless 2026-07-28 requests. Each section states where the eras differ. For transports, authorization, cancellation and progress, see [protocol.md](protocol.md). For the client side, see [client.md](client.md).

## Creating a server

A `Server` is an actor. You create it with a name and a version (optionally passing explicit capabilities), register handlers, and start it on a transport.

%include Examples/Snippets/Server/Server.swift create-server

The parameters of `Server.init`:

| Parameter | Purpose |
| --- | --- |
| `info` | An `Implementation` (`name`, `version`, `title`, `description`, `websiteURL`, `icons`). Sent as `serverInfo` in the `initialize` result, and as `_meta["io.modelcontextprotocol/serverInfo"]` on every stateless result, icons included: prefer `https` icon URLs to large `data:` URLs, which every result repeats. |
| `instructions` | Usage hints for the client's model. Sent in the `initialize` and `server/discover` results. |
| `capabilities` | Optional explicit features the server provides. When omitted (`nil`), capabilities are derived from registered handlers. See [Capabilities and extensions](#capabilities-and-extensions). |
| `configuration` | `isStrict`, served protocol versions and cache hints. |
| `requestStateProtection` | How `requestState` is sealed. See [Protecting requestState](#protecting-requeststate). |

`Server.Configuration` has these fields:

| Field | Default | Effect |
| --- | --- | --- |
| `isStrict` | `false` | Handshake era only: requests other than `initialize` and `ping` before `initialize` fail with -32600 "Server is not initialized", and notifications before it are ignored. Server-to-client requests check the client's declared capabilities. No effect behind a `StatelessHTTPServerTransport`. |
| `protocolVersions` | `Version.stateless + Version.handshake` | The revisions the server serves, newest first. `initialize` negotiates among the handshake revisions in this list. With no handshake revision, `initialize` and every handshake-era request fail with -32022. |
| `cacheHints`, `defaultCacheHint` | `[:]`, `.uncached` | See [Cacheable results](#cacheable-results). |
| `maximumConcurrentRequests` | `nil` (unlimited) | Concurrent application requests, including response delivery. Values below one clamp to one; invalid saved JSON counts are rejected. |
| `maximumQueuedRequests` | `0` | FIFO capacity for waiting request values when a concurrency limit is configured. Negative values clamp to zero; invalid saved JSON counts are rejected. |

Saved configurations keep `strict` as their JSON key, as in 0.12. The prerelease subscription keys
are now `maximumSubscriptionStreams`, `maximumSubscriptionStreamsPerPrincipal`, and
`maximumSubscriptionsPerStream`. Missing keys take defaults; negative counts throw
`DecodingError.dataCorrupted`. Constructing or mutating a configuration instead clamps negative
counts to zero, except `maximumConcurrentRequests`, whose non-`nil` values clamp to at least one.
Saved JSON rejects `maximumConcurrentRequests` below one and `maximumQueuedRequests` below zero.
A zero `maximumSubscriptionStreams` refuses every listen stream. A zero
`maximumSubscriptionStreamsPerPrincipal` does so only when a principal resolver is configured,
before resolving the caller. A zero `maximumSubscriptionsPerStream` permits no resource URIs or
task IDs, while still allowing list-change streams.
The per-stream cap applies separately to resource URIs and task IDs in `subscriptions/listen`.

`serveTasks`, `serveSkills`, and `serveAppResources` must be called before `start(transport:)`.
Each always advertises its extension, even when you pass explicit `capabilities:` to `Server.init`.

`Server.Configuration` accepts presets (`.default`, `.strict`, `.handshake`) or an array literal of options (`.strict`, `.handshake`, `.protocolVersions(...)`, `.cacheHints(...)`, `.defaultCacheHint(...)`, `.maximumSubscriptionStreams(...)`, `.maximumSubscriptionStreamsPerPrincipal(...)`, `.maximumSubscriptionsPerStream(...)`, `.maximumConcurrentRequests(...)`, `.maximumQueuedRequests(...)`). A strict server for handshake clients only:

%include Examples/Snippets/Server/Server.swift configuration

### Request admission

Admission is unlimited by default. To opt in, set `maximumConcurrentRequests`; `maximumQueuedRequests` defaults to zero, so configuring a limit alone refuses excess work immediately. Queued requests retain either a compact raw frame or already-decoded parameters, without handler tasks, and are admitted in FIFO order when capacity becomes available. The same limits cover single requests and items from every batch on that server connection, across both protocol eras and every transport.

%include Examples/Snippets/Server/Server.swift request-admission

Capacity is reserved before asynchronous HTTP context lookup or `admissionCheck`. Admitted requests still run the usual protocol checks, admission hook, and application handler. When both execution and queue capacity are exhausted, the server returns `MCPError.internalError("Server overloaded")` (-32603) through its existing bounded refusal queue, independently of application work. That queue retains at most 1,024 queued or actively sending payloads and 4 MiB; excess refusals are dropped with a warning rather than blocking reception.

With admission enabled, standalone ping requests and ping-only batches use a separate pool of four slots; mixed application/ping batches share application capacity, so application saturation or refusal bursts cannot consume ping capacity. Ping keeps the normal `admissionCheck` and custom handler behavior; at 2026-07-28 it remains unavailable and is rejected with -32601. The receive loop continues processing responses and cancellation notifications independently of all these pools. Admission does not limit notification handlers.

Cancelling a queued request removes it before its handler starts. Cancelling running work suppresses its response but retains its execution slot until the handler actually exits. A single response blocked on output also retains its slot. Completed batch items release their execution slots so a batch larger than the concurrency limit can finish; the final delivery retains a slot until its aggregate response is sent. Ordinary request and batch IDs are released before response sending begins, so a client can reuse an ID as soon as it receives the response; execution slots remain held until sending finishes.

An open `subscriptions/listen` stream releases its application slot after setup and continues under `maximumSubscriptionStreams` and `maximumSubscriptionStreamsPerPrincipal`. Stop, EOF, and restart discard queued work and isolate the old connection's completions from the new connection. Cancellation is cooperative: transport receive buffers, arbitrary handler allocations, batch response sizes, and host process deadlines are outside these limits. Non-cooperative handlers can outlive a stopped connection; a new connection starts fresh accounting. Batch item and response-byte budgets are deferred to a follow-up change.

### How the server tells the eras apart

The server classifies every request by `_meta["io.modelcontextprotocol/protocolVersion"]`:

- Absent, or a handshake revision: the request belongs to the `initialize` connection.
- Any other version: a stateless request. It must also carry `io.modelcontextprotocol/clientCapabilities`. `io.modelcontextprotocol/clientInfo` and `io.modelcontextprotocol/logLevel` are optional.

The two eras behave as follows:

| | 2025-11-25 and earlier | 2026-07-28 |
| --- | --- | --- |
| Opening | `initialize`, then `notifications/initialized` | None. Clients may send `server/discover`, which the SDK answers. |
| Client identity and capabilities | From `initialize`, for the whole connection | From the `_meta` of each request |
| `initialize`, `ping`, `logging/setLevel`, `resources/subscribe`, `resources/unsubscribe` | Served | -32601 |
| `server/discover`, `subscriptions/listen` | -32601 | Served by the SDK |
| Methods of undeclared capabilities | The handler runs if one is registered | -32601 "capability not declared by the server". If a handler is registered, the server logs a warning once for each method. |
| Server-to-client requests | Allowed | -32600. Return input requests instead. |
| Results | As the handler returns them | The SDK adds `resultType`, `_meta.serverInfo` and cache hints |
| `Configuration.isStrict` | Applies | Does not apply |

Classification errors:

| Code | Cause |
| --- | --- |
| -32602 | `protocolVersion` is not a non-empty string; `clientCapabilities` is missing or not an object; `clientInfo` is present but invalid. |
| -32022 | The version is not in `Configuration.protocolVersions`. `data` has `supported` (the configured list) and `requested`. |

Over HTTP, one `Server` on a `StatelessHTTPServerTransport` serves stateless requests, and a `Server` per session on a `StatefulHTTPServerTransport` serves handshake clients. See [protocol.md](protocol.md#routing-both-eras-on-one-endpoint) for routing. Stateful streams send keep-alive comments every 15 seconds
by default (`keepAliveInterval: nil` disables them). The stateful transport's
`prepare(servingProtocolVersions:)` filters configured versions to handshake revisions.
After `disconnect()`, both HTTP transports still run validators and responders first.
Route public `ServerCardResponder.response(to:)` and
`ProtectedResourceMetadataResponder.response(to:)` requests before looking up a session.
Metadata supports GET, HEAD and OPTIONS, returns
405 with Allow for other methods, and returns 500 if JSON encoding fails.

## Tools

A tool is a function the client's model can call. You can register tools individually with `addTool`—which derives `capabilities.tools(listChanged: true)` when `Server` is created with `capabilities: nil`, decodes typed `Decodable` arguments, serializes `Encodable` structured output, and emits `notifications/tools/list_changed` when `tools.listChanged` is `true`—or implement `tools/list` and `tools/call` directly with `setHandler(for:_:)`.

### Registering tools individually

`addTool` provides three non-ambiguous overloads: raw `[String: Value]` arguments, strongly typed `Decodable` arguments, and strongly typed `Decodable` arguments with `Encodable` structured output:

%include Examples/Snippets/Server/Tools.swift tools-high-level

- Decoding failures on typed `Decodable` or `Generable` arguments return a sanitized `CallTool.Result.error(...)` (`isError: true`, SEP-1303) so the model can correct its call (inline at 2026-07-28 without creating a task; wrapped in a task for 2025-11-25 task-augmented calls). Non-`MCPError`, non-`CancellationError` errors thrown by any `addTool` handler also become `isError: true` results using `LocalizedError.errorDescription` when available or `"The tool failed."` otherwise; `MCPError` and `CancellationError` propagate unchanged. Unknown tool names throw `MCPError.invalidParams` (-32602).
- The `output:` overload populates both `structuredContent` (when the value encodes as a JSON object) and a serialized JSON text block for clients that read only `content`.
- Call `remove()` on the returned `Server.ToolRegistration` or `server.removeTool(named:)` to unregister a tool at runtime; both emit `ToolListChangedNotification` when the server is running and declares `tools.listChanged == true`.
- If you install a low-level `ListTools` or `CallTool` handler with `setHandler(for:_:)`, it overrides the tool registry (and logs a warning); read `server.registeredTools` or delegate with `server.callRegisteredTool(_:context:)` inside your handler.

### Tool definitions

`Tool` has a `name`, an optional `title` and `description`, an `inputSchema` (a JSON Schema object as a `Value`), an optional `outputSchema`, `annotations` and `icons`. `Value` accepts Swift literals, so a schema reads like JSON:

%include Examples/Snippets/Server/Tools.swift tools-list

- Give each tool a unique name of 1 to 128 characters: ASCII letters, digits, `_`, `-` and `.`, such as `getUser`, `DATA_EXPORT_v2` or `admin.tools.list` (SEP-986). Names are case-sensitive. `Tool.isValidName(_:)` checks the format. The SDK lists a tool with another name, and logs a warning once for each such name, and for each name that a `tools/list` result has more than once. A Swift client logs a warning for each name that does not have the format.
- `description` defaults to `nil`; a `nil` description is left out of the JSON.
- `inputSchema` defaults to `["type": "object"]`, so parameterless tools can omit it (`Tool(name: "ping", description: "Checks health")`).
- `annotations` are hints for clients (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`, `title`). Clients must not trust them from untrusted servers.
- By default the SDK does not validate arguments against `inputSchema`. Check them in the handler, or turn on [schema validation](#schema-validation).

### JSON Schema

`inputSchema` and `outputSchema` are JSON Schema documents. The specification makes JSON Schema 2020-12 the default dialect: a schema without `$schema` is a 2020-12 schema, and a schema can name another dialect with `$schema` (SEP-1613, SEP-2106). The SDK keeps `inputSchema` and `outputSchema` as `Value`, so each keyword reaches the client unchanged, including `$schema`, `$defs`, `$ref`, `anyOf` and `oneOf`.

%include Examples/Snippets/Server/Tools.swift tools-json-schema

- The SDK does not interpret `$schema`: it supports no dialect itself, and it preserves tool schemas from any dialect. Declare a dialect with `$schema` when you do not mean 2020-12.
- Without a schema engine, the SDK does not validate a schema, and it does not validate arguments or structured output against one. The wire layer does not resolve `$ref` or `$defs`, and a Swift client never fetches a `$ref` from the network. Outside `GenerationSchema(jsonSchema:name:)` (which resolves local `#/...` references), a consumer that needs to follow them must do it.
- Elicitation uses a narrower, flat subset of JSON Schema, and `Elicitation.RequestedSchema` keeps only `title`, `description`, `properties`, `required` and `type` at the top level: see [Form fields](#form-fields).

### Schema validation

The SDK ships no JSON Schema engine. To check tools registered with `addTool` against their schemas, pass an engine as `schemaEngine` to `Server.init`. An engine is any type that conforms to `JSONSchemaEngine`: an adapter of a few dozen lines around a JSON Schema 2020-12 library.

%include Examples/Snippets/Server/Tools.swift tools-schema-validation

The SDK compiles each tool's schemas once, when the tool is registered, and checks every call off the server's actor:

- Arguments that do not match `inputSchema` become a tool result with `isError: true` that lists up to five issues (SEP-1303), and the handler does not run, so the model can correct the call.
- With an `outputSchema`, a successful completed call must include `structuredContent`. On handshake revisions the field can only hold an object, so the SDK allows omission when the schema's top-level `type` explicitly excludes objects. A `$ref`, `allOf` or omitted `type` alone grants no exception.
- A result whose `structuredContent` does not match `outputSchema` is a server fault: the client gets a -32603 internal error with a generic message. The error log names the tool, the number of issues and up to ten distinct keyword locations, such as `/properties/sum/type`. Those are positions in the tool's own output schema. Instance locations are built from the result's keys and engine messages can quote the result, so neither is logged. A tool error is passed through unchecked. For a task-backed call, the task fails with the same error.
- A schema that cannot be used (an unsupported dialect, an invalid schema, a `$ref` that cannot be resolved offline, a schema too deep or too large) fails every call to its tool with -32603, and the handler does not run. The reason is logged when the tool is registered, or when the server starts if it has no logger yet. The tool stays in `tools/list`: removing it would hide a configuration fault from clients and make the list depend on the engine, while a listed tool that fails closed shows the fault on both sides. Fix the schema, or remove the tool with the `ToolRegistration` that `addTool` returns.
- A check the engine cannot finish fails closed. On the arguments it becomes a tool error when the engine's budget ran out (`limitExceeded`, which smaller arguments can avoid) and -32603 for any other reason; on a result it becomes -32603.
- Before the engine sees a schema, the SDK refuses one nested deeper than 64 levels, with more than 100,000 nodes, or with a `$ref` or `$dynamicRef` that resolves to an `http`, `https`, `ftp`, `ws`, `wss` or `file` URI the schema does not declare with `$id` (except for the exact bundled 2020-12 meta-schema URIs). A network-path reference (`//host/...`) without an absolute base (none, or only a relative `$id`) counts as a network URI. A network-path `$id` without an absolute base cannot establish a local resource for itself or its descendants. An `$id` under an older dialect's keyword, such as `definitions`, declares nothing a 2020-12 engine could use. It follows JSON Pointer references into data keywords such as `const`, because an engine treats their targets as schemas.
- An engine must not fetch anything (a `$ref`, or the meta-schema a `$schema` names), must bound its work, and should use ECMA-262 semantics for `pattern`; the SDK cannot check that for it.
- A handler installed with `setHandler(for: CallTool.self)` bypasses the tool registry and is not checked, unless it delegates to `callRegisteredTool(_:context:)`, which checks.
- A typed tool (`addTool(_:arguments:output:)`) whose output schema does not describe an object returns no `structuredContent`, so at 2026-07-28 it fails output validation; give such tools an object output schema.

### Calling tools

There is one handler per method. A server with several tools switches on `params.name`. `params.arguments` is a `[String: Value]?`; read it with `stringValue`, `intValue`, `doubleValue`, `numberValue` (an integer or a double, as `Double`), `boolValue`, `arrayValue` and `objectValue`.

A string argument is always a `.string`, including a `data:` URL such as `data:image/png;base64,iVBORw0K...` — the SDK never parses or rewrites `data:` URLs automatically. If a tool accepts a `data:` URL string, parse and validate its media type, content, and size in your handler before storing, serving, or decoding it; when returning binary payloads in tool results, prefer typed content blocks such as `.image(_:mimeType:)` and `.audio(_:mimeType:)`.

%include Examples/Snippets/Server/Tools.swift tools-call

### Tool result content

`CallTool.Result` can be constructed from an array literal of `ContentBlock` values (`Tool.Content` is a typealias), or with static factories for a single block (`.text(_:)`, `.error(_:)`, `.image(_:mimeType:)`, `.audio(_:mimeType:)`, `.resource(_:)`, `.resourceLink(_:)`):

| Case | Wire `type` | Use |
| --- | --- | --- |
| `.text(_:annotations:meta:)` | `text` | Text for the model |
| `.image(_:mimeType:annotations:meta:)` | `image` | Image bytes, sent base64 |
| `.audio(_:mimeType:annotations:meta:)` | `audio` | Audio bytes, sent base64 |
| `.resource(_:annotations:meta:)` | `resource` | An embedded resource, with its text or bytes |
| `.resourceLink(_:)` | `resource_link` | A `Resource` link the client may read with `resources/read` |

%include Examples/Snippets/Server/Tools.swift tools-content

### Structured content

A tool with an `outputSchema` returns its data in `structuredContent`. `CallTool.Result.structured(_:content:isError:meta:)` (or `CallTool.Result(content:structuredContent:isError:meta:)`) takes a `Value` or any `Encodable` value and throws if it cannot be encoded. It converts an `Encodable` value with `Value(encoding:)`, which sends strings as written. A `Value` that you pass is kept as is. Send the same data as text too, for clients that read only `content`.

%include Examples/Snippets/Server/Tools.swift tools-structured

The SDK does not check `structuredContent` against `outputSchema`.

### Errors and isError

A tool can fail in two ways:

| Failure | How | What the client receives |
| --- | --- | --- |
| The tool ran and failed | Return `.error("...")` (a result with `isError: true`) | A normal result. The model reads the content and can correct its call. |
| The request is wrong | Throw an `MCPError` | A JSON-RPC error with that code |

Other errors thrown by a low-level `setHandler(for: CallTool.self)` handler become -32603 with the error's `localizedDescription` as the message. With high-level `addTool` registrations, non-`MCPError`, non-`CancellationError` errors instead become sanitized `isError: true` tool results (`LocalizedError.errorDescription` when available, or `"The tool failed."` otherwise) per SEP-1303. A handler that throws `CancellationError` sends no response: this is how a cancelled request ends.

Errors the SDK returns before the handler runs:

| Code | Cause |
| --- | --- |
| -32602 | The parameters do not decode as `CallTool.Parameters` (for example, `name` is missing). |
| -32601 | No `tools/call` handler, or (2026-07-28) the `tools` capability is not declared. |
| -32020 | (2026-07-28, HTTP) An `Mcp-Param-*` header does not match its argument. |

### Header parameters

At 2026-07-28 over HTTP, a client copies selected `tools/call` arguments into `Mcp-Param-<Name>` headers, so that gateways can route on them without reading the body (SEP-2243). Mark the argument in the input schema with `"x-mcp-header": "<Name>"`. Only `string`, `integer` and `boolean` properties reachable through `properties` from the schema root can be mirrored; `$ref` is not followed. An annotation anywhere else (under `items`, `anyOf`, `$defs` or another subschema keyword) makes the tool invalid, as an invalid name does. Header names must be HTTP tokens and unique, case-insensitively. A tool has at most 64 annotations, nested at most 32 `properties` deep: an `x-mcp-header` annotation on a `properties` chain deeper than 32 levels is rejected, while deeper unannotated `properties` stay valid. Misplaced annotations off the root `properties` chain are looked for down to the same total depth of 32 subschema levels from the root: one nested deeper off that chain is ignored, not mirrored and not rejected.

%include Examples/Snippets/Server/Tools.swift tools-headers

What the SDK does at 2026-07-28:

- On `tools/list`, it drops tools whose annotations are invalid and logs a warning. Handshake clients receive them unchanged. `Tool.headerParameters()` throws `Tool.HeaderParameter.AnnotationError` for the same tools, so check your tools at startup.
- On `tools/call` over an HTTP transport, it compares each `Mcp-Param-*` header with the argument and answers -32020 (HTTP 400) on a mismatch: a missing header, a header for an absent argument, invalid Base64, or a different value. To find the schemas, each call that needs them runs your `tools/list` handler through all its pages, up to 100, after any `admissionCheck`, with the call's `HandlerContext`: a list that differs per caller is read as that caller sees it. Nothing is kept between calls, so keep the handler cheap. A call without arguments and without `Mcp-Param-*` headers skips the lookup.
- The check fails closed: a call with `Mcp-Param-*` headers gets -32020 when the tool is not in the listing or the listing cannot be read (the handler throws, or there are more than 100 pages), and a call with arguments or `Mcp-Param-*` headers to a tool dropped for an invalid annotation gets -32020. A call with neither has nothing to check and runs.
- `StatelessHTTPServerTransport` checks `Mcp-Method` and `Mcp-Name` against the body and also answers -32020.

### Tools from Foundation Models

On macOS 26, iOS 26, visionOS 26 and watchOS 27 and later, a tool's schemas, arguments and results can be [Foundation Models](https://developer.apple.com/documentation/foundationmodels) `Generable` types instead of `Value`s. The API exists only where the framework does: it compiles out on Linux and with SDKs that do not have the framework, and it is unavailable on tvOS. An app that also runs on older systems keeps running there, because the framework is weak-linked; check with `if #available(macOS 26, iOS 26, visionOS 26, watchOS 27, *)` before using it.

A file that imports both `MCP` and `FoundationModels` sees two types named `Tool` and two named `Prompt`: write `MCP.Tool` / `FoundationModels.Tool` and `MCP.Prompt` / `FoundationModels.Prompt`.

%include Examples/Snippets/Server/FoundationModels.swift generable-tool

| API | What it does |
| --- | --- |
| `MCP.Tool(name:description:arguments:title:annotations:icons:execution:meta:)` | `inputSchema` is the generation schema of `arguments`, as JSON Schema. With `output:`, `outputSchema` too. Throws `GenerationSchema.JSONSchemaError` when a schema is not an object, as MCP requires: a `@Generable` enum or a `String` cannot be the arguments. |
| `params.arguments(as:)` | Decodes the call's arguments into a `@Generable` type. Arguments that do not match, integers outside IEEE-754 exact `Double` precision (`±2^53`), and non-finite numbers throw `MCPError.invalidParams`, so the client gets -32602. An integer literal too large for `Int` (above `2^31` on 32-bit watchOS) is already a rounded `Double` when it arrives. |
| `try CallTool.Result(_:isError:meta:)` | A structure becomes `structuredContent` (omitting null-valued object properties so it matches `outputSchema`), with its JSON as text; a string becomes text. Throws `EncodingError` on non-finite numbers (`NaN` or `Infinity`). |

The schema is the one Foundation Models generates: `@Guide` descriptions and bounds become `description`, `minimum`, `maximum`, `enum`, `pattern`, `minItems` and `maxItems`; nested types are under `$defs`; properties are in declaration order in `x-order`. As for any tool, the SDK does not validate remote arguments against `@Guide` constraints: decoding checks the structure and property types, so check ranges, counts and patterns in the handler.

An existing `FoundationModels.Tool` can be served unchanged. `MCP.Tool(_:title:annotations:icons:execution:meta:)` takes its name, description and parameters, and an output schema when its `Output` is a `Generable` object. `call(_:)` serves a `tools/call` with it:

%include Examples/Snippets/Server/FoundationModels.swift foundation-models-tool

`call(_:)` returns both invalid-argument decoding failures (per SEP-1303, matching `addTool`) and non-MCP errors the tool throws as a result with `isError: true`, so that the model can correct its call. For tool errors, the text is the error's `errorDescription` when it conforms to `LocalizedError`, and `The tool failed.` otherwise, because the bridged `localizedDescription` of other errors names your module and types; conform the error to `LocalizedError` (or catch errors in the tool) to send a specific message. It throws `MCPError` and `CancellationError` unchanged.

With the high-level server API, register a `FoundationModels.Tool` or a `@Generable` closure directly via `addTool` (invalid incoming arguments return `isError: true` per SEP-1303):

%include Examples/Snippets/Server/FoundationModels.swift foundation-models-high-level

[`Examples/foundation-models/main.swift`](../Examples/foundation-models/main.swift) (`FoundationModelsExample`) is a runnable checklist app that runs three `FoundationModels.Tool` types locally inside a `LanguageModelSession` and exports the same tools over a stdio MCP `Server` (`--mcp`) so external MCP clients such as OpenCode can call them against the same store.

## Prompts

A prompt is a message template the user selects in the client. Every prompt has a name and a list of string arguments. Register prompts individually with `addPrompt(_:handler:)`—which derives `capabilities.prompts(listChanged: true)` when `Server` is created with `capabilities: nil`, validates `isRequired` arguments automatically, and emits `PromptListChangedNotification` on dynamic changes when `prompts.listChanged` is `true`—or implement `prompts/list` and `prompts/get` directly with `setHandler(for:_:)`.

%include Examples/Snippets/Server/Prompts.swift prompts-high-level

Using low-level handlers directly:

%include Examples/Snippets/Server/Prompts.swift prompts-register

- `params.arguments` is a `[String: String]?`.
- High-level `addPrompt(_:handler:)` enforces `Prompt.Argument.isRequired` automatically and throws `MCPError.invalidParams` (-32602) for a missing required argument or an unknown prompt. With a low-level `setHandler(for: GetPrompt.self)` handler, `isRequired` is information for the client and the handler validates arguments itself.
- At 2026-07-28 `prompts/get` without the `prompts` capability fails with -32601.

### Prompt message content

A message is `.user(_:)` or `.assistant(_:)` with one `ContentBlock` (`Prompt.Message.Content` is a typealias). A string literal is text content.

| Case | Wire `type` |
| --- | --- |
| `.text(_:annotations:meta:)` | `text` |
| `.image(_:mimeType:annotations:meta:)` | `image` (bytes, sent base64) |
| `.audio(_:mimeType:annotations:meta:)` | `audio` (bytes, sent base64) |
| `.resource(_:annotations:meta:)` | `resource` |
| `.resourceLink(_:)` | `resource_link` |

%include Examples/Snippets/Server/Prompts.swift prompts-content

## Resources

A resource is data identified by a URI that the client can read, such as a file or a database schema. Register static resources and RFC 6570 Level-1 (`{var}`), reserved (`{+var}`), and path-segment (`{/var}`) URI templates individually with `addResource(_:handler:)` and `addResourceTemplate(_:handler:)`—which validate templates on registration (throwing `MCPError.invalidParams` for malformed or unsupported templates), derive `capabilities.resources(listChanged: true)` (preserving any `subscribe` flag) when `Server` is created with `capabilities: nil`, match static URIs before templates (ordered by longest literal prefix), throw `MCPError.resourceNotFound(uri:)` for unmatched URIs, coexist with `serveAppResources` and `serveSkills`, and emit `ResourceListChangedNotification` on dynamic changes when `resources.listChanged` is `true`—or register low-level handlers with `setHandler(for:_:)`.

> **Security note:** Percent-decoded URI template variable values—even from single-segment `{var}` or `{/var}` expressions—may contain `/`, `..`, or NUL bytes via percent-escapes such as `%2F`, `%2E%2E`, or `%00`. Handlers that map template variables to filesystem paths must canonicalize the resolved path and verify containment within an allowed root directory.

%include Examples/Snippets/Server/Resources.swift resources-high-level

Using low-level handlers directly:

%include Examples/Snippets/Server/Resources.swift resources-register

- `Resource` has `name`, `uri`, and optional `title`, `description`, `mimeType`, `size`, `annotations`, `icons` and `meta`.
- Throw `MCPError.resourceNotFound(uri:)` for an unknown URI. It is -32602 with `data.uri` (SEP-2164).
- At 2026-07-28 these methods without the `resources` capability fail with -32601.

### Binary resources

`Resource.Content.text(_:uri:mimeType:meta:)` sends `text`. `Resource.Content.binary(_:uri:mimeType:meta:)` takes `Data` and sends it base64-encoded in `blob`. Clients get the bytes from `body`.

### Resource templates

A `Resource.Template` describes a family of URIs with an RFC 6570 `uriTemplate`, such as `file:///project/{path}`. High-level `addResourceTemplate(_:handler:)` validates the template (supporting `{var}`, `{+var}`, and `{/var}`), matches incoming `resources/read` URIs by longest literal prefix, and passes the concrete URI and percent-decoded `variables` to your handler. Literal text that a URI cannot hold, such as non-ASCII characters or spaces, matches both as written and percent-encoded (`docs://ガイド/{page}` matches `docs://%E3%82%AC%E3%82%A4%E3%83%89/intro`); static resources match the same way, and your handler receives the URI as the client sent it. With a low-level `setHandler(for: ReadResource.self)` handler, the SDK does not match URIs against templates: the handler receives the concrete URI and decides what it refers to. Offer completions for template variables with a [completion](#completion) handler.

### Resource subscriptions

A client can ask to be told when a resource changes. The two eras use different methods.

**2025-11-25 and earlier.** The client sends `resources/subscribe` and `resources/unsubscribe`. The SDK has no built-in handlers for them: register both, or the client gets -32601. Use them to start and stop watching the source.

%include Examples/Snippets/Server/Resources.swift resources-subscribe

**2026-07-28.** These methods answer -32601. The client opens a `subscriptions/listen` stream with the URIs it wants. The SDK serves the stream; you register nothing. The SDK honors resource URIs only when the server declares `resources.subscribe: true`.

**Notifying in both eras.** Call `notify` with `ResourceUpdatedNotification` when a resource changes:

%include Examples/Snippets/Server/Resources.swift resources-updated

- Listen streams receive the update only if their filter lists the URI.
- On an `initialize` connection the SDK sends the update whether or not the client subscribed. Clients ignore updates for URIs they did not subscribe to; if yours must not see them, check the subscription before calling `notify`.
- The notification reports only the change. The client reads the resource again.

## List-changed notifications

A server whose tools, prompts or resources change at run time tells clients with `notifications/tools/list_changed`, `notifications/prompts/list_changed` or `notifications/resources/list_changed`. High-level `add*` and `remove*` APIs (`addTool`/`removeTool`, `addPrompt`/`removePrompt`, `addResource`/`removeResource`, `addResourceTemplate`/`removeResourceTemplate`) emit these notifications automatically while the server is running and the matching `listChanged` capability is declared, coalescing duplicate pending notifications for the same method. With low-level `setHandler(for:_:)` handlers, the SDK does not send them for you: call `notify` after each change. Declare `listChanged: true` on the matching capability: the flag says the server sends the notification, not that the list changed.

%include Examples/Snippets/Server/Notifications.swift list-changed

Prompts and resources follow the same pattern — declare `listChanged: true` on each capability and notify with `PromptListChangedNotification` or `ResourceListChangedNotification`:

%include Examples/Snippets/Server/Notifications.swift prompt-and-resource-list-changed

`Server.notify(_:)` delivers a notification outside a request:

| Situation | Delivery |
| --- | --- |
| The server has an `initialize` session | On the connection |
| Stateless clients | Only on `subscriptions/listen` streams whose filter asks for that kind |
| No transport (before `start` or after `stop`) | Throws `MCPError.notConnected` |

From inside a handler, call `context.notify(_:)` to send a notification on that request's stream (HTTP); list-changed and resource-updated notifications sent through it are also delivered to matching listen streams. For progress, call `context.reportProgress(_:total:message:)`.

### Listen streams

At 2026-07-28 there is no session and no standalone GET stream. A client opens a `subscriptions/listen` request whose response is a stream of notifications (SEP-2575). The SDK serves it:

1. It computes the honored filter: list changes only for capabilities declared with `listChanged: true`, resource URIs only with `resources.subscribe: true`.
2. It sends `notifications/subscriptions/acknowledged` with the honored filter as the first message.
3. It forwards every matching notification passed to `notify`. Each carries `_meta["io.modelcontextprotocol/subscriptionId"]`, the JSON-RPC id of the listen request.
4. The stream ends when the client cancels or disconnects, or when the server calls `closeSubscriptions()` or `stop()`. `closeSubscriptions()` ends every stream with the listen result. `stop()` does too, and waits until those results are sent before it closes the transport.

Each stream buffers the newest 256 notifications and drops older ones. The notifications mean "fetch again", so a dropped duplicate loses nothing.

At handshake, `subscriptions/listen` fails with -32601 "requires protocol version 2026-07-28 or later".

## Multi round-trip requests

A `tools/call`, `prompts/get` or `resources/read` handler sometimes needs input from the client: a user confirmation, a model completion or the client's roots. At 2026-07-28 a server cannot send requests to the client. Instead, the handler returns an input-required result (SEP-2322):

1. The handler returns `.inputRequired(_:meta:)` with an `InputRequirement` — `.requests(_:requestState:)` for input requests keyed by names it chooses (with optional `requestState`), or `.requestState(_:)` for state alone.
2. The client fulfills each request and sends the same request again, with `inputResponses` under the same keys and `requestState` echoed.
3. The SDK calls the handler again. The handler finds the answers in `params.inputResponses` and the state in `params.requestState`.

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-handler

The pieces:

| Type | Values |
| --- | --- |
| `InputRequirement` | `.requests([String: InputRequest], requestState: String? = nil)`, `.requestState(String)` |
| `InputRequest` | `.elicitation(_:)` (also `.elicitation(message:requestedSchema:meta:)` for a form and `.elicitation(message:url:elicitationID:meta:)` for a URL), `.sampling(_:)`, `.listRoots(meta:)` |
| `InputResponse` | Read with `.elicitation`, `.sampling` or `.roots` |
| `requestState` | A string the handler writes and reads as plaintext. The SDK seals it on the way out. |
| `resultType` | `.inputRequired` on such results, `.complete` otherwise |

A `data:` URL string in an answer arrives as a `.string`, as in [tool arguments](#calling-tools): in the `content` of an elicitation, for example text that a user typed into a form, and in the `input` of a sampling tool use. The same applies to the results of `requestElicitation` and `requestSampling`.

A result may carry `requestState` without input requests (`.inputRequired(.requestState(...))`). The client then retries with the state and no responses, which lets a long operation continue in steps.

### Several requests in one round

A round may ask for several things. Swift clients and the handshake bridge fulfill them concurrently.

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-several

### Handshake clients

The same handler serves earlier clients. For a handshake client, the SDK fulfills the input requests itself: it sends `elicitation/create`, `sampling/createMessage` or `roots/list` to the client, concurrently, and calls the handler again with the responses and the plaintext `requestState`. The client sees one `tools/call` with the final result.

- The bridge calls the handler at most 10 times. When the 10th call still asks for input, the call fails with -32603 "tools/call asked for input 10 times" (or the method name of the call).
- A result with only `requestState` is retried after 50 ms, doubling up to 250 ms, as a 2026-07-28 client does.
- The bridge checks the client's declared capabilities as at 2026-07-28, whatever `isStrict` says: a request the client cannot fulfill fails the call with -32021 before anything is sent.
- A failing client request fails the original call with -32603 "The client failed `<method>`: ...".
- When the client cancels the call, the outstanding requests are withdrawn with `notifications/cancelled`, and the handler is not called again.
- Batched requests are handled off the receive loop, so a batched call can wait for the client's answers.
- `inputResponses` and `requestState` sent by a handshake client are not part of its protocol. The SDK drops them before the handler runs.

At 2026-07-28 the client runs the rounds. The Swift client sends at most `Client.Configuration.multiRoundTrip.maximumRounds` (10) retries.

### Client capabilities

At 2026-07-28 the SDK checks each input request against the capabilities the client declared in the request's `_meta`. A request the client cannot fulfill fails the call with -32021 and `data.requiredCapabilities`. A URL elicitation needs `elicitation.url`. Check the capabilities first to return a useful result instead:

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-capabilities

### Sampling with tools

A sampling request can give the client's model tools (SEP-1577). The tools need not be tools of the server. The model answers with one tool use for each call and the stop reason `toolUse`. The handler runs the tools and asks again with the history: the messages so far, the assistant message with the tool uses, and a user message with the tool results. This handler keeps the history in `requestState`:

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-sampling-tools

- `tools` and `toolChoice` need the client's `sampling.tools` capability. An `includeContext` other than `none` needs `sampling.context`. Without them the call fails with -32021 at both eras.
- The SDK checks the messages of each sampling request before it goes to the client. Tool uses are in assistant messages, tool results in user messages. A message with tool results holds only tool results. Each tool use has a result in the next message, which is a user message. Each tool result answers a tool use in the message before it. A request that breaks a rule fails the call with -32603.
- Limit the rounds. On the last round, send `toolChoice: .disabled`: the model must then answer without tools.

### Errors

| Code | Cause |
| --- | --- |
| -32603 | The result has both content and input requests or `requestState`. Content is `content`, `structuredContent` or `isError` for tools; `messages` or `description` for prompts; `contents`, `timeToLive` or `cacheScope` for resources. |
| -32603 | `.inputRequired(.requests([:]))` with no `requestState` |
| -32603 | (Handshake) The 10th handler call still asks for input |
| -32603 | (Handshake) The client failed one of the bridged requests |
| -32603 | A sampling request breaks the rules for tool uses and tool results |
| -32021 | (Handshake) An input request needs a capability the client did not declare |
| -32021 | (2026-07-28) An input request needs a capability the client did not declare |
| -32602 | (2026-07-28) "Invalid or expired requestState" |
| -32602 | `inputResponses` is `null` |

### Protecting requestState

The client holds `requestState` between rounds, so what comes back is client input. By default the SDK seals the state with AES-256-GCM before it leaves the server and verifies each echo before the handler runs. Handlers read and write plaintext. Each sealed token is bound to:

- a time window: the time-to-live (default 600 seconds), renewed each round;
- the request: the method, the tool or prompt name or resource URI, and a digest of the arguments;
- the audience: the server name, or `RequestStateProtection.audience`;
- the principal, when `RequestStateProtection.principal` returns one for the request.

Any failure is answered with -32602 "Invalid or expired requestState". The reason (expired, request binding, audience, principal, unknown key, replayed) goes to the server log as a warning, never to the client.

A token can be echoed again until it expires: a client can repeat a round, or send an earlier round's token to go back. To accept each token once, pass `consume` to `RequestStateProtection`: it receives each verified token's unique id and expiry and returns whether the id is new; `false` rejects the token as replayed. When it throws, for example because the store cannot be reached, the round fails with -32603 instead. Back it with a store that every instance with the keys shares, and keep ids until their expiry. A client that retries a round after a lost response must then start the request again. Sealing applies to stateless requests only: the handshake bridge keeps the state in the server.

The default, `.ephemeral()`, uses a random key held by this process. It suits a single process, such as a stdio server or one HTTP instance. State from another instance, or from before a restart, is rejected, and the client must start the request again.

Servers with several instances share keys of at least 32 random bytes:

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-shared-keys

- `keys[0]` seals; every key verifies. To rotate, deploy `[old, new]` on every instance, then `[new, old]`, then `[new]` one time-to-live later.
- `RequestStateProtection(keys:)` and `AESGCMRequestStateCodec(keys:)` throw `AESGCMRequestStateCodec.KeyError` (with open `reason`: `.noKeys`, `.keyTooShort`, or `.duplicateKey`, plus `index`, `byteCount`, and `message`) for an empty list, a key shorter than `AESGCMRequestStateCodec.minimumKeyLength` (32 bytes), or a duplicate key.
- `principal` is a `PrincipalResolver` receiving the `Server.HandlerContext` (and may be `async`, for example to look up a session). Derive it from verified authentication, such as the subject of a validated bearer token, never from a header the client sets. State sealed for one principal fails for another. State sealed with a principal fails when none is returned, and the reverse.
- Servers that share keys but must not accept each other's state set different `audience` values.

A token is `v1.` followed by base64url(key id ‖ nonce ‖ ciphertext ‖ tag).

To use your own scheme, for example keys from a key service or server-side storage, implement `RequestStateCodec`. Both `seal` and `unseal` are `async throws`, so an actor or a key-service client can conform directly. `unseal` throws `InvalidRequestStateError` for a token it did not mint unchanged. The SDK still adds and checks the claims (expiry, binding, audience, principal) inside the payload.

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-codec

`requestStateProtection: .unprotected` turns protection off (`isEnabled` is `false`). The state crosses the wire as written and comes back unchecked:

%include Examples/Snippets/Server/MultiRoundTrip.swift mrtr-unprotected

## Tasks

A task lets a tool call outlive its request: the server answers at once with a task, and the client polls it until the result is ready. Tasks exist at two revisions, with different wire forms:

| | 2025-11-25 (SEP-1686) | 2026-07-28 (`io.modelcontextprotocol/tasks`, SEP-2663) |
|---|---|---|
| Who decides | The client asks with `task` on `tools/call` | The server, for clients that declare the extension |
| Declared as | `capabilities.tasks` in `initialize` | `extensions["io.modelcontextprotocol/tasks"]` in `server/discover` |
| Result | `tasks/result`, which waits for the task | Inlined in `tasks/get` |
| Input during the task | Server requests sent on the `tasks/result` stream | `inputRequests` in `tasks/get`, answered with `tasks/update` |
| Tool error (`isError`) | The task fails | The task completes |
| Listing | `tasks/list`, with a principal | None |

One handler serves both. Set the server up with `serveTasks(with:)`, declare each tool's `execution.taskSupport` in `tools/list`, and return `context.runAsTask` from the `tools/call` handler:

%include Examples/Snippets/Server/Tasks.swift tasks-server

`context.runAsTask` creates a task when the client can use one: it declared the extension (2026-07-28) or sent `task` (2025-11-25). The result then describes the task, and the work runs on after the handler returns. Otherwise the work runs inline and its result is returned. The `TaskContext` the work receives:

| Member | Effect |
|---|---|
| `requestInput(_:)`, `requestElicitation(message:requestedSchema:meta:)`, `requestElicitation(message:url:elicitationID:meta:)` | Asks the client and waits. In a task the requests are reported with the task; inline they go to the client directly (handshake), or fail with -32021 at 2026-07-28, where inline work cannot ask. The SDK renames a key the task used before. |
| `setStatusMessage(_:)` | Sets the task's `statusMessage`. |
| `reportProgress(_:total:message:)` | Progress for the call's token: for the task's lifetime at 2025-11-25, nothing in a 2026-07-28 task. |
| `isTask`, `taskID`, `handlerContext` | Whether the work runs as a task, its id, and the context of the request that started it. |

The work's outcome becomes the task's: a returned result completes it (a 2025-11-25 task with an `isError` result fails), an `MCPError` fails it as is, any other error fails it with -32603, and cancelling the task cancels the work.

Which tools may run as tasks comes from the `tools/list` handler's output, read for each `tools/call` with the caller's context:

| `execution.taskSupport` | 2025-11-25 | 2026-07-28 |
|---|---|---|
| absent, `forbidden` or unknown | A call with `task`: -32601 | Never a task |
| `optional` | The client's choice | A task for clients that declare the extension |
| `required` | A call without `task`: -32601 | Clients that do not declare the extension: -32021 |

`execution` reaches clients only at 2025-11-25; the SDK removes it from `tools/list` at other revisions. A tool whose work asks for input should be `required`: at 2026-07-28 inline work cannot ask.

### Task managers

A `TaskManager` runs the work and keeps the tasks in a `TaskStore` (`InMemoryTaskStore` by default). Give every `Server` of the process the same manager: a stateful HTTP server creates one per session, and a task outlives the session that created it. Custom stores can override `records(owner:startingAt:limit:)` for paged `tasks/list` queries and `update(_:ifUnchangedFrom:)` for atomic conditional updates across concurrent writers; both have default implementations.

%include Examples/Snippets/Server/Tasks.swift tasks-manager

| `TaskManager.Configuration` | Default | Effect |
|---|---|---|
| `defaultTimeToLive` | 1 hour | A task's lifetime when the client asks for none |
| `maximumTimeToLive` | 24 hours | A longer lifetime the client asks for is shortened |
| `pollInterval` | 1 second | The interval suggested to clients |
| `maximumActiveTasks` | 1000 | At the limit, a `required` tool or a 2025-11-25 call with `task` fails with -32603 "Too many tasks are running"; any other call runs inline |
| `maximumActiveTasksPerPrincipal` | 100 | The same, per principal; only with a principal |
| `sendsStatusNotifications` | `true` | 2025-11-25: the server that created a task sends `notifications/tasks/status` when its status changes |

Without `principal` (`PrincipalResolver`), any client that knows a task id can read, answer and cancel the task. Ids carry 128 random bits, and 2025-11-25 clients cannot list tasks. With one, a task is visible only to the principal that created it (-32602, as for an unknown task, to anyone else), and 2025-11-25 clients may list theirs. A caller `principal` returns `nil` for gets no tasks: a `required` tool fails with -32603, any other runs inline, and it sees and lists none. A task is a durable handle, not durable execution: its work runs in this process. After a restart, a stored task that was working has no work behind it.

### Work outside the task

Work that another system runs, such as a job queue, finishes the task itself with `try await TaskManager.complete(id:with:)` or `try await TaskManager.fail(id:with:)` (both are `async throws`). Both also end the task's work, which waits with `waitUntilFinished()`:

%include Examples/Snippets/Server/Tasks.swift tasks-external

### Task methods and errors

| Method | 2025-11-25 | 2026-07-28 |
|---|---|---|
| `tasks/get` | The task | The task with its outcome or `inputRequests` |
| `tasks/update` | -32601 | Records the responses, any subset; unknown keys are ignored; empty acknowledgement |
| `tasks/cancel` | The cancelled task; a finished task: -32602 | Empty acknowledgement, for a finished task too |
| `tasks/result` | Waits, then the call's result with related-task `_meta`, or its error; a cancelled task: -32603 | -32601 |
| `tasks/list` | The caller's tasks, 100 a page, with a principal; -32601 without | -32601 |

At 2026-07-28 a client that did not declare the extension gets -32021 for `tasks/get`, `tasks/update` and `tasks/cancel`, before any task is looked up, and for a listen stream that names tasks. An unknown, expired or foreign task id is -32602. A response in `tasks/update` that does not fit its request is -32602. Over HTTP, `Mcp-Name` must carry the task id (-32020 otherwise).

### Notifications

At 2025-11-25 the server that created a task sends `notifications/tasks/status` on its connection each time the status changes. At 2026-07-28 a client names tasks in `SubscriptionFilter.taskIDs` on a `subscriptions/listen` stream; the acknowledgement keeps the caller's own tasks, and each change arrives as `notifications/tasks` with the task as `tasks/get` returns it. Both are optional for clients, which keep polling.

## Skills

A skill is a directory of files with a `SKILL.md` at its root, whose YAML frontmatter has a `name` and a `description` ([Agent Skills](https://agentskills.io/specification)). The skills extension (SEP-2640) serves each file as a resource, at `skill://<skill-path>/<file-path>`, and lists the skills with `skills/list`. `serveSkills(_:listsInResources:)` serves an array of `SkillPackage`s in memory, and `serveSkills(from:listsInResources:)` serves any `SkillCatalog`:

%include Examples/Snippets/Server/Skills.swift skills-server

The server then:

- declares `extensions["io.modelcontextprotocol/skills"]`, with `directoryRead` when the catalog reads directories, and the `resources` capability;
- answers `skills/list`, `skills/get` (-32602 for a URI that is not a skill) and `resources/directory/read` (-32602 for a URI that is not a directory);
- answers `resources/read` of a skill file from the catalog, before your `resources/read` handler, which serves your other resources and never sees a skill file: an access check in your handler does not cover skills. Check access in the catalog, or refuse the client in the `admissionCheck` passed to `Server.init`;
- adds the skills' `SKILL.md` to `resources/list`, with the name and description of their frontmatter: the first page is your handler's first page and the catalog's first page, so a client that reads one page sees both; later pages continue your listing, then the catalog's. The cursors are the server's; your handler sees its own. Pass `listsInResources: false` to leave `resources/list` to your handler.

At 2026-07-28 `skills/list` and `skills/get` carry [cache hints](#cacheable-results), and a client that calls them on a server that does not declare the extension gets -32601. At handshake revisions the same methods are served when the extension is declared.

### Skill packages

`SkillPackage` is one skill, from a directory or from files in memory. The path is where the skill sits in the namespace; its last segment is the skill's name:

%include Examples/Snippets/Server/Skills.swift skills-package

Creating a package checks the skill and throws `SkillPackage.ValidationError` for one that does not follow SEP-2640:

| Rule | Example |
|---|---|
| A UTF-8 `SKILL.md` at the root, starting with YAML frontmatter, between `---` lines, that has `name` and `description` | `name: refunds` |
| The name: 1 to 64 lowercase letters, digits and single hyphens, not at either end | `pdf-processing`, not `PDF` or `a--b` |
| The last segment of the path is the name | `acme/billing/refunds` for `refunds` |
| Path segments of letters, digits, `-`, `.`, `_` and `~` | |
| File paths relative, inside the skill, and free of ASCII control characters | `references/FORMS.md`, not `../x` |
| No file is also the directory of another | not both `a` and `a/b` |
| At most 512 files and 16 MiB, unless `enforcesLimits` is `false` | Hosts need not accept more |

The package computes the entry: every file with the SHA-256 and length of its bytes, `SKILL.md` first, and the frontmatter as JSON. The frontmatter is read as YAML 1.2 with the core schema, as the other implementations read it: `yes` and `2024-01-01` stay strings. Read from a directory, files whose names start with `.` or contain an ASCII control character are skipped, and so are links that lead out of the directory or to a file under such a name inside it. Files are sent as `text` when they are UTF-8 with a textual MIME type, chosen from the extension, and as `blob` otherwise.

`InMemorySkillCatalog` serves packages, 100 to a page, and reads every directory of the namespace: each skill's root and subdirectories, and the prefixes of the paths, such as `skill://acme`. Of packages with the same skill URI, the last one is served; when packages have nested skill roots, the package with the longest matching root takes precedence for overlapping paths and file/directory collisions, independent of listing order, while non-overlapping files from enclosing packages remain accessible. Avoid including a nested skill's files in an enclosing package: because `resources/read` serves the deepest package's bytes for an overlapped path, loading the enclosing skill fails digest or size verification on those files, and an enclosing skill whose `SKILL.md` URI is shadowed as a directory drops out of `skills/list`, `resources/list`, and `skills/get` until the shadowing skill is removed. A cursor it did not issue, or past the end, is -32602. Mutate the catalog at run time with `add(_:)` (replacing a matching skill URI in place while preserving listing order), `remove(uri:)`, or `replaceSkills(with:)`. After mutating the catalog, send a `ResourceListChangedNotification`, and declare `capabilities: [.resources(listChanged: true)]`, as the snippet above does: `serveSkills` declares `resources` without it, and listen streams carry the notification only when it is declared.

### Custom catalogs

A `SkillCatalog` answers four questions, each with the request's `Server.HandlerContext`: a page of the listing (`listSkills(cursor:context:)`), the entry of a skill (`skill(uri:context:)`), the contents of a file (`readResource(uri:context:)`), and, optionally, the children of a directory (`readDirectory(uri:cursor:context:)`). The listing may be empty or partial: a skill that is not listed is still served by URI. A skill generated on each read has no digests to publish; its entry says `resources: "dynamic"`:

%include Examples/Snippets/Server/Skills.swift skills-catalog

## Server Cards

A Server Card is a public JSON document that describes a server before a client connects: its name, version, description, endpoints and the protocol versions they serve (SEP-2127). It lists no tools, resources or prompts, and no capabilities. The SDK follows the `modelcontextprotocol/ext-server-card` extension at `526201bb`. Clients find a card's URL in an AI Catalog, or at the recommended location, `<endpoint>/server-card`:

%include Examples/Snippets/Server/ServerCards.swift server-card

- `ServerCard(info:endpoint:protocolVersions:name:description:)` takes the identity from `Implementation` and adds one Streamable HTTP remote. A card needs a name in reverse-DNS format with one `/`, such as `com.example/weather`, and a description of 1 to 100 characters. Give the server the same name: a client compares the card with the `serverInfo` it gets when it connects.
- `ServerCardResponder` checks the card when you create it. It answers GET `<endpointPath>/server-card` with `application/mcp-server-card+json`, an `ETag`, `Cache-Control: public, max-age=3600` (`maxAge:`) and `Access-Control-Allow-Origin: *`. A GET with an `If-None-Match` that matches the `ETag` gets 304 and no body, `HEAD` gets the headers (with `Content-Length`), `OPTIONS` gets 204 for a CORS preflight, and other methods get 405.
- Call `response(to:)` before the MCP endpoint, as the snippet does. When the card's path reaches a transport, put the responder first in its pipeline instead.
- A card is public: put no credentials, internal hosts or user data in it, and serve it over https.
- To publish a changed card, create a new responder.

## MCP Apps

MCP Apps (SEP-1865) lets a tool show its results in an interactive HTML view, which the host renders in a sandboxed frame. A view is a resource with a `ui://` URI and the MIME type `text/html;profile=mcp-app`; a tool refers to it in `_meta.ui`. The SDK follows the `io.modelcontextprotocol/ui` extension at `ext-apps` `v2.0.4` (`7af9a75d`). `serveAppResources(_:)` serves the views:

%include Examples/Snippets/Server/Apps.swift apps-server

The server then:

- declares `extensions["io.modelcontextprotocol/ui"]` and the `resources` capability;
- answers `resources/read` of a view before your `resources/read` handler, with the HTML as `text` (or base64 `blob` for `.blob`) and `_meta.ui` on the content item. Other URIs, also other `ui://` URIs, go to your handler, so you can serve views that change;
- adds the views to `resources/list` with `_meta.ui` on the entry, so a host can review the metadata before it reads a view. The first page is your handler's first page and the views' first page, as for [skills](#skills). At 2026-07-28 a merged page has the shortest `timeToLive` of its pages and is `.private` when any of them is; a page without hints, such as the views', counts with the [cache hint](#cacheable-results) of `resources/list`. Pass `listsInResources: false` to leave them out; hosts then find them through the tools.

`UIResource(uri:name:html:title:description:ui:)` throws `UIResource.ValidationError` for a URI that does not start with `ui://` in lowercase. A later view with the URI of an earlier one replaces it. Call `serveAppResources` before starting the server; another call before startup replaces the views. It always advertises the MCP Apps extension, even with explicit capabilities.

`UIResourceMetadata` is the view's configuration:

| Field | What the host does with it |
|---|---|
| `csp` | Allows the declared origins as an array literal of directives (`.connect(...)`, `.resources(...)`, `.frames(...)`, `.baseURIs(...)`) or via `connectDomains` (network requests), `resourceDomains` (scripts, styles, images, fonts, media), `frameDomains` (nested frames), and `baseURIDomains`. Without `csp`, the host uses a policy that allows no external origin |
| `permissions` | Can grant the camera, the microphone, the location and clipboard writes. A view must not assume them |
| `domain` | A dedicated origin for the view, in a format that the host defines |
| `prefersBorder` | Shows a border and background, or not. Without it, the host decides |

`Tool.ui` is the tool's `UIToolMetadata`: `resourceURI`, and `visibility`. Without `visibility`, the agent and the view can both call the tool. `[.app]` hides the tool from the agent, for tools that only the view calls; `[.model]` keeps the view from calling it. The setter keeps the other keys of `_meta`.

A tool result must make sense without the view: give it `content` with text, for hosts without views, and put the data that the view reads in `structuredContent`. `context.clientUISettings` is the extension settings that the client declared, if any. A server can give tools their `ui` only for clients that render views, but at 2026-07-28 a `tools/list` result that differs by client should have the `.private` [cache scope](#cacheable-results). It is simpler to list the same tools for every client.

The SDK does not implement the View-Host bridge (`ui/initialize` and the other `ui/*` messages between a view and its host).

## Requests to the client

`requestSampling` and `listRoots` are deprecated by the specification (SEP-2577); elicitation is not. See [Deprecated by the specification](rough_edges.md#deprecated-by-the-specification).

Handshake clients accept requests from the server. Inside a handler, call them on `Server.HandlerContext` so they belong to that client request:

| Method | Request | Client capability |
| --- | --- | --- |
| `context.requestSampling(messages:modelPreferences:systemPrompt:includeContext:temperature:maxTokens:stopSequences:tools:toolChoice:meta:)` | `sampling/createMessage` | `sampling`; `sampling.tools` for `tools` or `toolChoice` |
| `context.requestElicitation(message:requestedSchema:meta:)` | `elicitation/create` (form) | `elicitation` |
| `context.requestElicitation(message:url:elicitationID:meta:)` | `elicitation/create` (URL) | `elicitation` |
| `context.requestInput(_:)` | Any mix of elicitation, sampling and roots | The capabilities each entry needs |
| `server.listRoots()` | `roots/list` | `roots` |

%include Examples/Snippets/Server/MultiRoundTrip.swift server-requests

- Send them through the handler's `context`, as the snippet does. The request then belongs to that client request, as SEP-2260 requires, and over HTTP it goes on that request's stream. Calling a context operation after the handler returned throws `MCPError.requestFinished`, and after the request is cancelled throws `CancellationError`. `Server` also exposes `requestSampling`, `requestElicitation(message:requestedSchema:meta:)`, `requestElicitation(message:url:elicitationID:meta:)` and `listRoots()` for requests not tied to a client request, because 2025-11-25 allows it; the SDK logs one warning for each method (`sampling/createMessage`, `elicitation/create`). `roots/list` is not checked.
- In strict mode they fail with -32601 when the client did not declare the capability. Otherwise the request is sent, and a client without a handler answers with an error.
- `requestSampling` with `tools` or `toolChoice` fails with -32601 when the client did not declare `sampling.tools`, also when the server is not strict: the specification forbids the request. It fails with -32602 when the messages break the rules in [Sampling with tools](#sampling-with-tools). It checks both before it sends the request.
- At 2026-07-28 they throw -32600 "... cannot be sent at protocol version 2026-07-28". Use [multi round-trip requests](#multi-round-trip-requests), which serve both eras. On `Server` (outside a handler), the connection decides: a request throws once the connection has served a stateless request, or when the server serves no handshake revision.
- Behind a `StatelessHTTPServerTransport`, calling `Server.requestSampling`, `Server.requestElicitation` or `Server.listRoots` throws -32600 "... cannot be sent outside a client request": the transport has no stream for it.

### Form fields

A form elicitation sends `requestedSchema`: a flat object whose `properties` are the fields. The field kinds, `default` values, choices (`enum`, or `oneOf` with titles) and multi-select arrays are listed in [Form fields](client.md#form-fields) in the client guide. The SDK sends the schema as you write it and returns the user's answer as received.

%include Examples/Snippets/Server/MultiRoundTrip.swift elicitation-form

- The SDK does not validate the schema, and it does not check `content` against it. The specification says a server SHOULD validate what it receives, so check the types and bounds in the handler, as the snippet does. A client can return a value outside the schema, such as a choice that is not in `enum`.
- `action` is `.accept`, `.decline` or `.cancel`. Only a form `.accept` is expected to carry `content`, though the SDK decodes whatever the client sends; always check `answer.action == .accept` before reading `content`.
- A field with a `default` is a suggestion for the form. Do not rely on the answer to include it: read each field with a fallback.
- Do not ask for secrets such as passwords or API keys in a form. The specification forbids it. Use URL elicitation instead.
- The snippet serves handshake clients. At 2026-07-28, return the same schema in an input request: see [multi round-trip requests](#multi-round-trip-requests).

### Roots

`listRoots()` is deprecated with roots (SEP-2577). Until roots are removed, a server for handshake clients fetches them in the handler that needs them. When the client sends `notifications/roots/list_changed`, mark them stale, and fetch them again in the next handler, as `RootsCache` does:

%include Examples/Snippets/Server/MultiRoundTrip.swift server-roots

`notifications/roots/list_changed` exists only in the handshake era. At 2026-07-28 return a `.listRoots()` input request instead, as in [Several requests in one round](#several-requests-in-one-round): the client sends its roots with the retry.

## Cacheable results

At 2026-07-28 the results of `tools/list`, `prompts/list`, `resources/list`, `resources/templates/list`, `resources/read` and `server/discover` carry cache hints (SEP-2549):

- `timeToLive`: how long the client may reuse the result (encoded as `ttlMs` in whole milliseconds). `.zero` means stale at once.
- `cacheScope`: `.public` (any client, and shared caches, may reuse it) or `.private` (only this client).

The SDK fills in hints the handler leaves `nil`, from `Configuration.cacheHints` keyed by method name, else `Configuration.defaultCacheHint`. The default is `CacheHint.uncached`: `timeToLive` `.zero`, `.private`.

%include Examples/Snippets/Server/Caching.swift cache-configuration

A handler sets its own hints on the result; they win over the configuration:

%include Examples/Snippets/Server/Caching.swift cache-result

- The SDK fills in hints for stateless requests only. Hints a handler sets are encoded for handshake clients too.
- Input-required results get no hints.
- Every stateless result also gets `resultType: "complete"` (unless the handler set another) and `_meta["io.modelcontextprotocol/serverInfo"]`.
- `timeToLive` values below `.zero` in the configuration are sent as 0.

## Completion

A server can suggest values for prompt arguments and resource template variables as the user types. Register completion handlers individually with `addCompletion(for:argument:handler:)`—using `.prompt(named:)` or `.resource(uri:)`—which derives `capabilities.completions` when `Server` is created with `capabilities: nil`, prefers argument-specific handlers over reference-wide (`argument: nil`) fallbacks, and automatically enforces the specification's 100-item limit:

%include Examples/Snippets/Server/Utilities.swift completion-high-level

- Prompt references match by `name` only (`title` is ignored). Unmatched references or arguments return an empty result (`values: []`).
- Call `remove()` on the returned `Server.CompletionRegistration` or `server.removeCompletion(for:argument:)` to unregister a completion handler.
- If you install a low-level `Complete` handler with `setHandler(for:_:)`, it overrides the completion registry (and logs a warning); delegate with `server.completeRegisteredArgument(_:context:)` inside your handler.

Using a low-level `completion/complete` handler directly (declare the `completions` capability or omit `capabilities:`): `params.reference` names the prompt (`.prompt`) or template (`.resource`), `params.argument` has the name and the partial value, and `params.context?.arguments` has the arguments already resolved.

%include Examples/Snippets/Server/Utilities.swift completion

- Return at most 100 values. Low-level `setHandler(for: Complete.self)` handlers do not enforce the limit automatically; `addCompletion` clamps results over 100 values with `hasMore = true`.
- At 2026-07-28 `completion/complete` without the `completions` capability fails with -32601.

## Logging

Logging is deprecated by the specification (SEP-2577), with roots and sampling. It works on every revision that has it. To migrate, log to stderr (stdio) or use OpenTelemetry. See [Deprecated by the specification](rough_edges.md#deprecated-by-the-specification).

From a handler, send log messages to the client with `context.log(level:logger:data:)`; outside a handler, `Server.log(level:logger:data:)` sends without attaching to a request. `data` is a `Value` or any `Encodable` (`Codable` on `Server`) value. `LogLevel` is `Comparable`, from `.debug` to `.emergency`. Declare the `logging` capability so that clients know they may set a level.

The eras choose the level differently:

| | 2025-11-25 and earlier | 2026-07-28 |
| --- | --- | --- |
| How the client sets the level | `logging/setLevel` request, once | `_meta["io.modelcontextprotocol/logLevel"]` on each request |
| Who stores it | The SDK, per connection, when the server declares `logging` | The SDK, per request |
| Who filters | `log` drops messages below the level; before the client sets one, it sends every message | `context.log` drops messages below the level, and all messages when the request set none |
| `logging/setLevel` | Served by the SDK, or by your `SetLoggingLevel` handler; without the `logging` capability, -32601 | -32601 |

%include Examples/Snippets/Server/Utilities.swift logging-level

Outside a handler, `Server.log(level:logger:data:)` applies the connection's `logging/setLevel` level, if any. The messages are `notifications/message` notifications; called through `context.log`, they go on the stream of the request being handled.

## Handler context

Every request handler receives a `Server.HandlerContext` as its second parameter (`setHandler(for:) { params, context in ... }`). It describes the request being handled and provides the request-scoped operations (`notify`, `reportProgress`, `log`, `requestSampling`, `requestElicitation`, `requestInput`, `runAsTask`):

| Property | Handshake request | Stateless request |
| --- | --- | --- |
| `requestID` | The JSON-RPC ID of the request | Same |
| `method` | The method of the request, such as `tools/call` | Same |
| `meta` | The request's `_meta`, if any | Same |
| `protocolVersion` | The version negotiated by `initialize` (`nil` before it) | From `_meta` |
| `clientCapabilities` | From `initialize` | From `_meta` |
| `clientInfo` | From `initialize` | From `_meta`, if sent |
| `logLevel` | `nil` | From `_meta`, if sent |
| `isStateless` | `false` | `true` |
| `profile` | `ProtocolProfile` of `protocolVersion`: flags such as `allowsServerRequests`, `usesSubscriptionsListen`, `usesStandardHeaders` | Same |
| `httpRequest` | The `HTTPRequest`, if the transport provides one | Same |
| `inputResponses` | Bridged answers from multi round-trip retries, if any | From the request's `inputResponses`, if sent |
| `requestState` | Plaintext state echoed from the previous round, if any | Unsealed from the request's `requestState`, if sent |

Read capabilities from the context, not from what one client sent earlier: at 2026-07-28 each request declares its own.

%include Examples/Snippets/Server/Context.swift handler-context

### HTTP context

`httpRequest` is the originating `HTTPRequest` (method, headers, body, path), from the transport's `httpRequest(for:)`. `StatefulHTTPServerTransport` and `StatelessHTTPServerTransport` return it; `StdioTransport` and `InMemoryTransport` return `nil`. `HTTPRequest.value(forHeader:)` looks headers up case-insensitively and joins repeated ones; `values(forHeader:)` returns the value of each field line.

%include Examples/Snippets/Server/Context.swift http-context

Pass `context` explicitly to helpers or into `Task.detached`. Its data properties stay readable after the handler returns; its operations throw `MCPError.requestFinished` once the handler returns, or `CancellationError` if the request is cancelled.

## Capabilities and extensions

When `capabilities` is omitted (`nil`, the default) in `Server.init`, the SDK derives server capabilities automatically from high-level registrations (`addTool`, `addPrompt`, `addResource`, `addResourceTemplate`, `addCompletion`) and application handlers registered with `setHandler(for:_:)`, and merges them with SDK extensions (`serveTasks(with:)`, `serveSkills(_:listsInResources:)`, `serveSkills(from:listsInResources:)`, `serveAppResources(_:listsInResources:)`). High-level registrations for tools, prompts, and resources automatically enable `listChanged: true` on their capability. Built-in default handlers (`initialize`, `ping`, `server/discover`, `subscriptions/listen`, and the default `logging/setLevel` handler) do not trigger derivation, so a server with no application handlers advertises `{}`.

Pass explicit `capabilities:` (for example `capabilities: [.tools(listChanged: true), .resources(subscribe: true)]` or `capabilities: []`) when you need `listChanged` with low-level `setHandler(for:_:)`, `.resources(subscribe: true)` for 2026-07-28 `subscriptions/listen` without registering handshake `resources/subscribe` handlers, `experimental`, `extensions`, the built-in `logging/setLevel` handler, or exact control over advertised capabilities. Passing any non-`nil` value disables automatic derivation. The server sends its capabilities in the `initialize` and `server/discover` results, and checks them on each stateless request.

| Capability | Methods | How it is enabled / options |
| --- | --- | --- |
| `tools` | `tools/list`, `tools/call` | Derived from `addTool` (sets `listChanged: true`) or `setHandler`; option `listChanged` |
| `prompts` | `prompts/list`, `prompts/get` | Derived from `addPrompt` (sets `listChanged: true`) or `setHandler`; option `listChanged` |
| `resources` | `resources/list`, `resources/templates/list`, `resources/read`, `resources/subscribe` (handshake), `resources/unsubscribe` (handshake) | Derived from `addResource` / `addResourceTemplate` (sets `listChanged: true`, preserving `subscribe`) or `setHandler` (`resources/subscribe` sets `subscribe: true`); options `listChanged`, `subscribe` |
| `completions` | `completion/complete` | Derived from `addCompletion` or `setHandler` |
| `logging` | `logging/setLevel` (handshake) | Derived from `setHandler(for: SetLoggingLevel.self)`; declare explicitly to use the SDK's built-in handler |
| `tasks` (2025-11-25) | `tasks/get`, `tasks/result`, `tasks/cancel`, `tasks/list` | Set by `serveTasks(with:)`; see [Tasks](#tasks) |
| `extensions["io.modelcontextprotocol/skills"]` | `skills/list`, `skills/get`, `resources/directory/read` | Set by `serveSkills(_:)` / `serveSkills(from:)`, or derived from `setHandler` (also derives `resources`; `resources/directory/read` enables `directoryRead`); see [Skills](#skills) |

At 2026-07-28 the SDK answers -32601 for the methods of an undeclared capability, and listen streams honor only the declared `listChanged` and `subscribe` options. At handshake a registered handler runs whether or not the capability is declared, so omit `capabilities:` for automatic derivation or declare every capability you implement.

`experimental` carries non-standard features as `[String: Value]`. `extensions` declares protocol extensions keyed by identifier, with extension-defined settings (SEP-2133). Clients declare theirs the same way; read them per request from the handler context.

%include Examples/Snippets/Server/Context.swift capabilities

## Pagination

`tools/list`, `prompts/list`, `resources/list` and `resources/templates/list` can return their items in pages. The request carries an optional `cursor`; the result carries `nextCursor` when more items follow. The cursor is an opaque string chosen by the server. Answer -32602 for a cursor you did not issue.

%include Examples/Snippets/Server/Context.swift pagination

- The SDK does not paginate for you: a handler that ignores `cursor` returns everything in one page.
- The [header parameter](#header-parameters) check pages through `tools/list` to find a tool's schema, up to 100 pages.
- Clients loop until `nextCursor` is `nil`. See [client.md](client.md#calling-tools).

## Lifecycle

`start(transport:)` registers the built-in handlers, connects the transport and starts the receive loop. It returns once the loop is running. `waitUntilFinished()` returns when the loop ends normally: when the transport finishes its receive stream, for example when stdin closes, when the stream throws `MCPError.connectionClosed` because the peer closed the connection, and after `stop()`. It throws any other error the stream throws, for example `MCPError.transportError` when a read from stdin fails, so a stdio server can exit with a failure status. Every caller gets the same outcome, and a call after the end gets it at once. Each `start` begins a new run, after any `stop()` in progress has disconnected its transport: from then on a call waits for that run, and a call before then gets the stopped run's outcome. When `start` throws after beginning a run, for example because the transport fails to connect, the wait throws the same error until the next `start`; a `start` while a run is already active throws `MCPError.alreadyConnected` without affecting it. A `stop()` while `start` is still connecting ends the run normally instead, and `start` throws `MCPError.connectionClosed`. Cancelling the caller doesn't end the wait: to stop the server on cancellation, call `stop()` from a cancellation handler, as below, and the wait returns once `stop()` has disconnected the transport. `stop()` ends the listen streams, cancels the loop, fails pending server-to-client requests with `MCPError.connectionClosed` and disconnects the transport. A `stop()` or `start` called while a `stop()` is in progress waits until that one has disconnected the transport.

%include Examples/Snippets/Server/Server.swift lifecycle-run

### The admission check

Pass an `admissionCheck` (`Server.AdmissionCheck`) to `Server.init` to gate requests not covered by an initialized session:

%include Examples/Snippets/Server/Server.swift lifecycle-admission-check

The check runs in the dispatcher before the handler (including when you replace the built-in `initialize` handler), with the request's `HandlerContext`:

- for `initialize` at the handshake revisions, with `clientInfo` and `clientCapabilities` read from its parameters;
- for every 2026-07-28 request, with the values from its `_meta`;
- behind `StatelessHTTPServerTransport`, for every handshake request other than `initialize`, with `nil` client info and capabilities (the request has no session);
- for any handshake request received before a session is initialized (such as `ping` or requests on a non-strict server), with `nil` client info and capabilities.

It does not run for later requests of an initialized handshake session. Throw from it to refuse the request: an `MCPError` goes back as is, any other error as -32600.

`initialize` errors:

| Code | Cause |
| --- | --- |
| -32600 | "Server is already initialized": a second `initialize` on the same connection or session. Behind a `StatelessHTTPServerTransport` every `initialize` is answered. Also a non-`MCPError` thrown from `admissionCheck`. |
| -32022 | `Configuration.protocolVersions` lists no handshake revision |
| any | An `MCPError` thrown from `admissionCheck` |

The server answers with the requested version if it is a handshake revision in `Configuration.protocolVersions`, otherwise with the first handshake revision in that list.

### Built-in handlers and registration

`start` registers method handlers for `initialize`, `ping`, `server/discover`, `subscriptions/listen` and, with the `logging` capability, `logging/setLevel`, and adds a notification handler for `notifications/cancelled`. A handler of yours for one of these methods is kept, whether you registered it before or after `start`. Replace a built-in handler only on purpose, as in [protocol_versions.md](protocol_versions.md#stateless-only); a `SetLoggingLevel` handler of yours means `log` no longer knows the level.

- `setHandler(for:_:)` keeps one handler per method. A second registration for the same method replaces the first.
- `addNotificationHandler(for:_:)` adds a handler; several handlers for one notification all run. Errors they throw are logged.
- Register handlers before `start`, so that the first request finds them. Registering later works too.
- Each request runs in its own task, so handlers run concurrently. The `Server` actor serializes only its own state; protect yours with an actor.

### Shutdown

Call `stop()` when the process should exit, for example from a signal handler or a [Swift Service Lifecycle](https://github.com/swift-server/swift-service-lifecycle) `Service`. `stop()` calls `closeSubscriptions()` first. To end listen streams without stopping the server, for example before a rolling restart, call `closeSubscriptions()`.

The SDK does not depend on Swift Service Lifecycle: add the `swift-service-lifecycle` package to your application, and the `ServiceLifecycle` product and swift-log's `Logging` product to its target. On a signal in `gracefulShutdownSignals`, a `ServiceGroup` starts a graceful shutdown and does not cancel its services. The service below stops the server on graceful shutdown and on cancellation. It returns when the transport closes. By default, the group then fails with "A service has finished unexpectedly". To exit without an error, the example sets `successTerminationBehavior` to `.gracefullyShutdownGroup`:

```swift
import Logging
import MCP
import ServiceLifecycle

struct MCPService: Service {
    let server: Server

    func run() async throws {
        try await server.start(transport: StdioTransport())
        // Returns when the transport closes, or once `stop()` has disconnected it; throws
        // when the transport fails.
        try await withTaskCancellationOrGracefulShutdownHandler {
            try await server.waitUntilFinished()
        } onCancelOrGracefulShutdown: {
            Task { await server.stop() }
        }
    }
}

let server = Server(name: "MyServer", version: "1.0.0", capabilities: [.tools])
// Register your handlers here.
let service = ServiceGroupConfiguration.ServiceConfiguration(
    service: MCPService(server: server),
    // When the client closes the connection, exit without an error.
    successTerminationBehavior: .gracefullyShutdownGroup
)
let serviceGroup = ServiceGroup(
    configuration: ServiceGroupConfiguration(
        services: [service],
        gracefulShutdownSignals: [.sigterm, .sigint],
        logger: Logger(label: "my-server")
    )
)
try await serviceGroup.run()
```

See [testing.md](testing.md) for running a server against a client in-process, and [troubleshooting.md](troubleshooting.md) for common errors.
