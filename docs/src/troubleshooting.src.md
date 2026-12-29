# Troubleshooting

This guide shows how to see what the SDK does, and lists common failures with
their causes and fixes. Most failures are JSON-RPC errors: find the code in
[Common failures](#common-failures).

If a transport reports `Message longer than 16 MiB`, `SSE line longer than 16 MiB`,
`SSE event data longer than 16 MiB`, or `JSON response body longer than 16 MiB`,
raise `maximumMessageLength` when creating `StdioTransport`, `NetworkTransport`,
or `HTTPClientTransport`. Pass `Int.max` for no limit. Base64 adds about one third
to binary sizes. HTTP server request-body limits belong to the host framework.

## Logging

### Transport loggers

`Client` and `Server` log through their transport's `logger`. Every built-in
transport defaults to a logger with a no-op handler, so
`LoggingSystem.bootstrap(_:)` alone shows nothing: pass a `Logger` to the
transport.

%include Examples/Snippets/Guides/Troubleshooting.swift logging-logger

The SDK logs at these levels:

| Level | Events |
|---|---|
| `trace` | Every request, notification and response the client and server process, with method and id; stdio messages received, with their size |
| `debug` | Connection and disconnection of `Client`, `Server` and most transports; cancellations; in-memory messages sent and received, with their size; the client's fallback from `server/discover` to `initialize`; notifications dropped by `StatelessHTTPServerTransport` |
| `info` | In-memory transport connection and disconnection; `StatefulHTTPServerTransport` session start and end; `HTTPClientTransport` GET stream connection and reconnection |
| `warning` | Responses for unknown requests; unexpected messages; tools dropped for an invalid `x-mcp-header`; a rejected `requestState`, with the reason |
| `error` | Errors in the message loops; handler errors for notifications |

`StreamLogHandler` filters at `info` unless you set `logLevel`. A stdio server
must not log to standard output, which carries its messages: use
`StreamLogHandler.standardError`, the swift-log default.

### Recording the messages

The loggers do not print message bodies. To see them, wrap the transport:

%include Examples/Snippets/Guides/Troubleshooting.swift logging-wire

Pass `WireLog(transport, logger:)` to `connect(transport:)` or
`start(transport:)` instead of the transport. Each line is the direction and
the JSON message. `WireLog` adopts `TransportWrapper`, which forwards
everything it doesn't implement to the wrapped transport, so an HTTP
transport behind it keeps its headers and sessions.

### HTTP traffic

The HTTP server transports take `HTTPRequest` values from your HTTP server,
so log the request and the `HTTPResponse` in your adapter: method, path,
`MCP-Protocol-Version`, `Mcp-Session-Id`, `Mcp-Method`, `Mcp-Name` and the
status code. On the client side, a proxy or a `URLProtocol` subclass in the
`URLSessionConfiguration` shows the traffic of `HTTPClientTransport`.

## Reading errors

A failed request throws `MCPError`. `code` is the JSON-RPC code, `data` the
`data` member, and `localizedDescription` combines a fixed prefix with the
detail.

%include Examples/Snippets/Guides/Troubleshooting.swift errors-inspect

Errors that are not `MCPError` come from the transport or from your own
handlers on the client side. A handler error that is not an `MCPError`
reaches the peer as -32603 with the error's description.

## Common failures

| Symptom | Section |
|---|---|
| -32601 Method not found | [-32601](#-32601-method-not-found) |
| -32602 Invalid params, Invalid or expired requestState, resource not found | [-32602](#-32602-invalid-params) |
| -32600 Invalid request | [-32600](#-32600-invalid-request) |
| -32020 Header mismatch | [-32020](#-32020-header-mismatch) |
| -32021 Missing required client capabilities | [-32021](#-32021-missing-required-client-capabilities) |
| -32022 Unsupported protocol version | [-32022](#-32022-unsupported-protocol-version) |
| HTTP 400, 404, 405 and other statuses | [HTTP status codes](#http-status-codes) |
| A feature that works in one era only | [Era mix-ups](#era-mix-ups) |
| `transportError` with an `OAuthAuthorizationError` | [OAuth failures](#oauth-failures) |
| A request that never completes | [Timeouts](#timeouts) |

### -32601 Method not found

| Detail | Cause | Fix |
|---|---|---|
| `<method> is not available at protocol version 2026-07-28` | The method was removed at 2026-07-28: `initialize`, `ping`, `logging/setLevel`, `resources/subscribe`, `resources/unsubscribe`. | Use the client methods, which switch per era: `ping()` sends `server/discover`, `setLoggingLevel(_:)` sets the `_meta` level, `subscribeToResource(uri:)` opens a listen stream. |
| `<method>: capability not declared by the server` | A stateless request for a feature whose capability the server does not declare. If a handler is registered, the server logs a warning once for each method (`<method> has a handler, but the server does not declare the capability it belongs to, ...`). | Omit `capabilities:` on `Server.init` to derive capabilities from registered handlers, or declare the capability in explicit `capabilities:`. |
| `<method> requires protocol version 2026-07-28 or later` | `server/discover` or `subscriptions/listen` in the handshake era. | Connect with `.automatic`, the default; see [protocol_versions.md](protocol_versions.md#protocol-modes). |
| `Unknown method: <method>` | No handler is registered. `Server` has no built-in handler for `resources/subscribe` or `resources/unsubscribe` (it registers `logging/setLevel` automatically only when `capabilities.logging` is declared). On the client, a server request without a client handler: for example an elicitation the server sends for an input-required result. | Register the handler with `setHandler(for:_:)`, or on the client `setElicitationHandler(_:)`, `withSamplingHandler`, `withRootsHandler`. |
| `<Feature> is not supported by the server` | A `.strict` client checked the server's capabilities before sending. | Check `connectionInfo?.capabilities` first, or use the default configuration. |
| `<Feature> is not supported by the client` | A `.strict` server checked the client's capabilities before a server request. | Declare the capability in `Client(info:capabilities:)`. |
| `No handler registered for <method>` | The client received an input request it has no handler for. | Register the handler. |

### -32602 Invalid params

| Detail | Cause | Fix |
|---|---|---|
| `Invalid params for <method>: ...` | The parameters do not decode as the method's `Parameters`, including `inputResponses: null`. | Fix the request; omit `inputResponses` instead of sending `null`. |
| `Missing or invalid _meta field "io.modelcontextprotocol/clientCapabilities"` | A stateless request without valid client capabilities. Also `Invalid _meta field` for a bad `protocolVersion` or `clientInfo`. | Send the full `_meta` envelope; `Client` does this. |
| `Missing _meta field "io.modelcontextprotocol/protocolVersion"` | An HTTP request whose `MCP-Protocol-Version` header names a stateless revision, without the version in `_meta`. | Send both. |
| `params._meta["io.modelcontextprotocol/protocolVersion"] is required` | A request without a `_meta` version to a server that serves no handshake revision (`protocolVersions: Version.stateless`); `data.supported` lists the versions it serves. | Send the `_meta` envelope; an `.automatic` `Client` does this. |
| `params._meta.progressToken must be a string or an integer` | A `progressToken` that is `null`, a boolean, a fraction, an array or an object, in any revision. | Use a string or an integer; `ProgressToken.random` makes one. |
| `Invalid or expired requestState` | The `requestState` of an input-required round did not verify. The server logs the reason at `warning` (`requestState rejected`). | See below. |
| A message with `data.uri` | The resource does not exist: the client decodes it as `MCPError.resourceNotFound(uri:message:)`. Servers throw that case. | Match `resourceNotFound`. |

A sealed `requestState` fails to verify when:

- it was changed, or was not issued by this server;
- its round is older than the time to live, 600 seconds by default;
- another process sealed it: the default key, `.ephemeral()`, exists only in
  one process and does not survive a restart;
- it was sealed for another method, tool, prompt, resource, arguments,
  audience or principal.

For several instances, or across restarts, give every instance the same keys
with `RequestStateProtection(keys:)` (which throws
`AESGCMRequestStateCodec.KeyError` for an empty list, a key shorter than 32
bytes, or a duplicate key). After a rejection, the client must start
the request again without `requestState`. See [server.md](server.md#protecting-requeststate).

### -32600 Invalid request

| Detail | Cause | Fix |
|---|---|---|
| `<method> cannot be sent at protocol version 2026-07-28` | A handler of a stateless request called `context.requestSampling` or `context.requestElicitation`, or code outside a handler called `Server.requestSampling`, `Server.requestElicitation` or `Server.listRoots` on a connection that served a stateless request or a server that serves no handshake revision. | Return an input-required result; see [Era mix-ups](#era-mix-ups). |
| `<method> cannot be sent outside a client request: the transport has no stream for it` | Code called `Server.requestSampling`, `Server.requestElicitation` or `Server.listRoots` behind a `StatelessHTTPServerTransport`. | Call `context.requestSampling` or `context.requestElicitation` from the handler of the request that needs the answer. |
| `Server is already initialized` | A second `initialize` reached the same `Server` on a connection or session. | Use one `Server` per session or connection. |
| `Server is not initialized` | A `.strict` server received a request before `initialize`. | Connect with `connect(transport:)`, which initializes. |
| `<method> requires input; enable Configuration.multiRoundTrip or use send(_:)` | `callTool`, `getPrompt` or `readResource` received an input-required result while `multiRoundTrip.isEnabled` is `false`. | Enable it, or call `send(_:)` and run the rounds. |
| `subscriptions/listen requires protocol version 2026-07-28 or later` | `Client.listen(for:)` on a handshake connection. | Register list-changed handlers instead; the server sends the notifications on the connection. |

### -32020 Header mismatch

At 2026-07-28, HTTP requests repeat parts of the body in headers (SEP-2243).
`StatelessHTTPServerTransport` answers HTTP 400 and -32020 when:

- `Mcp-Method` is missing or differs from the JSON-RPC method;
- `Mcp-Name` is missing or differs from `params.name` (`tools/call`,
  `prompts/get`) or `params.uri` (`resources/read`);
- the `MCP-Protocol-Version` header differs from the `_meta` version, or is
  missing while `_meta` names a stateless revision.

`Server` answers -32020 when the `Mcp-Param-*` headers of a `tools/call` do not
match the arguments that the tool's schema marks with `x-mcp-header`, when a
call carries `Mcp-Param-*` headers for a tool it does not list, and for a call
with arguments or `Mcp-Param-*` headers to a tool with an invalid annotation.
The schemas come from your `tools/list`
handler, called for each such `tools/call` with the caller's context: a tool
missing from the list that caller sees is refused when headers are sent.

`Client` computes these headers into `options.headers` of `send(_:options:)`,
and `HTTPClientTransport` sends them. A mismatch usually means a proxy changed
or removed headers, or a hand-built request. A custom or wrapping transport
receives `Mcp-Method`, `Mcp-Name`, and `Mcp-Param-*` in `options.headers` of
`send(_:options:)`, and must pass `options` on; a wrapper that adopts
`TransportWrapper` and doesn't implement `send(_:options:)` forwards them
unchanged. Values that are not printable ASCII are sent as
`=?base64?<Base64>?=`.

### -32021 Missing required client capabilities

At 2026-07-28, a handler returned input requests for capabilities that the
request's `_meta` does not declare: elicitation (`form` or `url`), sampling
or roots. `data.requiredCapabilities` lists them, and
`MCPError.missingRequiredClientCapabilities` carries them as
`Client.Capabilities`.

- Client: declare the capability in `Client(info:capabilities:)` and register the
  matching handler.
- Server: check `context.clientCapabilities` before
  asking, and return a result that works without the input.

In the handshake era the server sends the request itself; a client without a
handler answers -32601.

### -32022 Unsupported protocol version

| Source | Cause |
|---|---|
| `Server` | A stateless request for a version that is not in `Configuration.protocolVersions`. |
| `ProtocolVersionValidator` | An `MCP-Protocol-Version` header the transport does not serve. |
| `StatefulHTTPServerTransport` | A request whose header names a stateless revision; the data lists the handshake revisions it serves (`prepare(servingProtocolVersions:)`, else `Version.handshake`). |

`data.supported` lists the versions the server serves. A `.automatic` client
retries with one of them, or falls back to `initialize`; a `.stateless(version:)`
client throws. Over HTTP, route requests with a
stateless `MCP-Protocol-Version` to a `StatelessHTTPServerTransport`
(`HTTPRequest.statelessProtocolVersion`). See
[protocol_versions.md](protocol_versions.md).

### HTTP status codes

Server transports:

| Status | Transport | Cause |
|---|---|---|
| 400 | both | Empty body or invalid JSON-RPC after header and session checks; an unsupported `MCP-Protocol-Version` header (-32022). |
| 400 | stateless | At 2026-07-28, JSON-RPC errors -32600, -32602, -32020, -32021 and -32022. |
| 400 | stateful | No session yet (`Session not initialized`), a missing `Mcp-Session-Id` (also after the session ended), a second `initialize` on the session, an unknown `Last-Event-ID`, a stateless request (-32022). |
| 403 | both | An `Origin` header that the `OriginValidator` does not allow. |
| 404 | stateless | At 2026-07-28, -32601; any request after the transport stopped. |
| 404 | stateful | An unknown or expired `Mcp-Session-Id`, including any ID sent after the session ended; with `sessionPrincipal:`, a request whose principal did not create the session (after token rotation, or a principal lookup that returned `nil`). |
| 405 | stateless | An unsupported method after validation. The transport sets `Allow: POST`; a responder's 405 keeps its own `Allow` header. Validator 2xx, 304, Bearer challenge 400, 401, 403, 421, 500 and 503 responses take precedence. |
| 405 | stateful | An unsupported method after validation. The transport sets `Allow: GET, POST, DELETE`; a responder's 405 keeps its own `Allow` header. Validator 2xx, 304, Bearer challenge 400, 401, 403, 421, 500 and 503 responses take precedence. |
| 406 | both | An `Accept` header without `application/json` (stateless), or without both `application/json` and `text/event-stream` (stateful POST). |
| 409 | stateful | A second GET stream for the session. |
| 415 | both | A POST whose `Content-Type` is not `application/json`. |
| 421 | both | A `Host` header that the `OriginValidator` does not allow. |
| 503 | stateless | The transport stopped before the server answered, or a POST that passed its validators before `connect()`. |
| 503 | stateful | A POST, GET or DELETE whose session was created, or dropped by a refused `initialize`, during each of three runs of its validators, or that passed them before `connect()`. |

The stateless transport's default validators are `OriginValidator.localhost()`,
`AcceptHeaderValidator(mode: .requiresJSON)`, `ContentTypeValidator()` and
`ProtocolVersionValidator()`. Behind a proxy or on a public host, pass
`validators:` with `OriginValidator(allowedHosts:allowedOrigins:)` listing the
public host names and the browser origins you allow. A server behind a proxy
is often an internal service that a web page visited by an employee can reach
through DNS rebinding; the Host and Origin checks stop that, and the MCP
specification requires the Origin check. `OriginValidator.disabled` turns off
both `Host` and `Origin` validation: use it only when every request is
authenticated and no browser can reach the server, or when an upstream proxy
rejects disallowed `Host` and `Origin` values itself. If you build an adapter on
`HTTPTypes` (for example with Hummingbird), copy `request.authority` into a
`Host` header field when constructing `MCP.HTTPRequest`; `HTTPTypes` removes
`Host` from `headerFields`, which otherwise leaves `Host` validation inactive.

`HTTPClientTransport` delivers the JSON-RPC error of a non-2xx response as
the request's error when the error's ID is the request's ID. Otherwise it throws
`MCPError.transportError(_:)` with an `HTTPStatusError`, whose description is
`Bad request` (400), `Session expired` or `Endpoint not found` (404),
`Method not allowed` (405), `Request timeout` (408), `Too many requests` (429),
or `Server error: <status>` (5xx). A 404 to a POST that carried the session
ID sets `isSessionExpired`, drops the session ID and stops the GET stream. A 404
on the GET stream stops the stream and keeps the session ID: the next request
carries it, receives the server's 404 and reports `isSessionExpired`. The
client does not initialize a new session on its own; after an expired session,
connect a new client. The Go and Python clients behave the same way.

A POST response stream that ends before its response, and that the transport
cannot resume, fails its request with -32603: `The server closed the response
stream without a response or an event ID to resume from` (the stream had no
event IDs), or `The response stream could not be resumed` (the server refused
the GET with `Last-Event-ID`, closed the stream 10 times in a row without a
new message, or the stream reached the 1000-resumption lifetime cap). The server keeps
no events for replay; the Go SDK's server, for example, has no event store by
default. At 2026-07-28 there is no resumption, and the message is
`The server closed the response stream without a response`.

### Era mix-ups

Each era has features the other lacks; see
[protocol_versions.md](protocol_versions.md#features-by-version).

| Symptom | Cause | Fix |
|---|---|---|
| `requestSampling`, `requestElicitation` or `listRoots` fails with -32600 | The handler serves a stateless request. | Return an input-required result, which works in both eras (below). |
| A raw `logging/setLevel` fails with -32601 at 2026-07-28 | The method was removed. | Call `Client.setLoggingLevel(_:)`, or set `Configuration.logLevel`. Servers read `context.logLevel`. |
| `logging/setLevel` fails with -32601 in the handshake era | The server does not declare the `logging` capability. | Declare it; the server then answers `logging/setLevel`. |
| No log notifications at 2026-07-28 | The request's `_meta` has no log level, or the message is below it. | Set `Client.Configuration.logLevel`. |
| No list-changed notifications at 2026-07-28 | They are sent only on listen streams. | Register the list-changed handler on the client, declare `listChanged` on the server, and send with `server.notify(_:)`. |
| A `.handshake` client cannot connect to a stateless-only server | The server refuses `initialize`. | Connect with `.automatic`. |

A handler that asks for input in both eras:

%include Examples/Snippets/Guides/Troubleshooting.swift era-neutral-input

At 2026-07-28 the client answers the input request and retries. For
`initialize` clients the server sends `elicitation/create` itself and calls
the handler at most 10 times. The client needs the elicitation capability
(-32021 without it) and an elicitation handler in both eras. Without the
handler, the call fails with -32601 at 2026-07-28 and with -32603 for
`initialize` clients, which answer the server's `elicitation/create` with
-32601.

### OAuth failures

`HTTPClientTransport` reports OAuth failures as
`MCPError.transportError(_:)` with the `OAuthAuthorizationError`; match its
`code`. Without an authorizer, a 401 or 403 is an `HTTPStatusError` (described
as `Authentication required` and `Access forbidden`).

| Description starts with | Code | Cause |
|---|---|---|
| `Authorization server issuer mismatch` | `authorizationServerIssuerMismatch` | The metadata's `issuer` differs from the issuer its URL was built from (RFC 8414 §3.3), for example by case or a trailing slash on a path. Only a trailing slash on a root issuer is tolerated. To trust such a server, set it in `endpointOverrides.authorizationServer`; with `.jwtBearer`, a configured server must name itself too, since its issuer is the audience of the assertion. |
| `Authorization metadata at <url> is unavailable: ...` | `metadataUnavailable` | Discovery got a network error, a timeout or a status other than 404 and 410. Nothing is cached; the next request tries again. |
| `Authorization response issuer mismatch` | `authorizationResponseIssuerMismatch` | The redirect's `iss` differs from the metadata's `issuer`. The comparison is exact. |
| `Authorization response is missing the iss parameter` | `authorizationResponseMissingIssuer` | The server advertises `authorization_response_iss_parameter_supported`, and the redirect has no `iss`. |
| `Authorization server metadata must include code_challenge_methods_supported` | `pkceCodeChallengeMethodsMissing` | The metadata does not advertise PKCE. |
| `Authorization server metadata must support PKCE S256` | `pkceS256NotSupported` | The metadata lists PKCE methods without `S256`. |
| `No authorization server was found` | `missingAuthorizationServer` | The protected resource metadata names no authorization server. |
| `The jwt-bearer grant requires an assertion provider` | `assertionProviderMissing` | `grantType` is `.jwtBearer` and `assertionProvider` is `nil`. |
| `The jwt-bearer grant needs endpointOverrides.authorizationServer or tokenEndpoint` | `authorizationServerNotConfigured` | `.jwtBearer` without a configured authorization server or token endpoint, or `enterpriseManaged` with `authorizationServer: nil`, and `allowsDiscoveredAuthorizationServer` is off. Configure the server, or set the option to let the MCP server's metadata choose it. |
| `The assertion audience` | `assertionAudienceMismatch` | With `allowsDiscoveredAuthorizationServer`, the assertion's `aud` is neither the discovered issuer nor its token endpoint, or the assertion is not a JWT with an `aud` claim. It is not sent. Return an assertion for `context.audience`. |
| `Token exchange issued` | `issuedTokenTypeMismatch` | The identity provider returned another token type than requested, for example an access token instead of an ID-JAG. |
| `Token request failed with status 400 (oauth_error: invalid_grant)` | `tokenRequestFailed` | With `.jwtBearer`: the assertion is expired, has the wrong audience, or is not trusted. The request is not retried. |
| `Authorization response state mismatch` | `authorizationResponseStateMismatch` | The redirect does not belong to this authorization request. |
| `The protected resource requires DPoP-bound tokens` | `dpopRequired` | The protected resource metadata has `dpop_bound_access_tokens_required: true`; set `OAuthConfiguration.dpop`. With it set, the authorization server issued a Bearer token: configure it to issue DPoP-bound tokens. |
| `The authorization server does not accept ES256 DPoP proofs` | `dpopAlgorithmUnsupported` | `dpop_signing_alg_values_supported` lacks `ES256`, the only algorithm the SDK signs with. |
| `Token request failed with status 400 (oauth_error: use_dpop_nonce)` | `tokenRequestFailed` | The token endpoint asked for a nonce twice in a row, or sent no `DPoP-Nonce` header. |
| `Token response is invalid` | `tokenResponseInvalid` | Among other causes: a body that is not a token response, a `token_type` other than `Bearer`, or `DPoP` for a request without `dpop`. |
| `Client registration failed with status` | `registrationRequestFailed` | The registration endpoint (RFC 7591) refused the client; `oauthError` has its `error`, such as `invalid_redirect_uri`. A status of `unknown` means the response was not HTTP. |
| `Client registration response is invalid` | `registrationResponseInvalid` | The registration endpoint answered 2xx with an unusable client information response: missing or empty `client_id`, a secret-based `token_endpoint_auth_method` without a non-empty `client_secret`, or an unsupported `token_endpoint_auth_method`. |
| `Authorization server metadata is missing authorization_endpoint` | `authorizationEndpointMissing` | `grantType` is `.authorizationCode`, and the metadata names no authorization endpoint. |
| `Authorization endpoint cannot be made into an authorization request URL` | `authorizationEndpointInvalid` | The metadata's `authorization_endpoint` is not a URL that the authorization request's query can be added to. The error names it without user information, query or fragment, or as `<url>` when it can't be read. Fix the metadata. |
| `Authorization request failed` | `authorizationRequestFailed` | The authorization endpoint returned an HTTP error (`statusCode`) or redirected with an RFC 6749 §4.1.2.1 error response (`oauthError`, such as `access_denied` or `invalid_scope`, and optional sanitized `detail` from `error_description`). |

A DPoP client that keeps asking for authorization after a relaunch has stored
tokens bound to a key it no longer has: the authorizer discards a token whose
`keyThumbprint` differs from the configured key's, with its refresh token.
Persist the key with the tokens.

`HTTPClientTransport` follows redirects to `http` and `https` URLs. It doesn't
follow one to another scheme, to a loopback host from a remote host, from
`https` to `http`, or from a loopback host to `http` on a host that is not a
loopback host: the request fails with the 3xx's `HTTPStatusError`, and the
transport logs a warning with the reason. On the same origin (scheme, host and
port) the request keeps `Proxy-Authorization`, `Cookie` and `Mcp-Session-Id`,
from the transport, the `requestModifier` or the configuration's
`httpAdditionalHeaders`. Without an authorizer it keeps `Authorization` too;
with one, it gets the authorizer's headers for the new URL, with a new DPoP
proof, since no redirect keeps the first request's `DPoP`, and no
`Authorization` when the authorizer has none for it, even if the
`requestModifier` or the configuration set one: a 401 there is a challenge for
the endpoint, as for any request. A redirect to another origin removes those
headers, for that hop and every later one, including a hop back to the first
origin. With an authorizer, the 401 or 403 the request then gets fails it with
`protectedResourceMismatch`, whose description names the URL the server
redirected to: configure that URL as the endpoint. Without an authorizer, the
request fails with that `HTTPStatusError`. An error the authorizer throws while
the transport follows a redirect fails the request with that error, and the
transport logs a warning naming the redirect's target.

Issuer mismatches are configuration errors on the server side: the issuer in
the metadata must equal the URL that serves it, with no other normalization.
The previous release accepted such metadata; see
[migration.md](migration.md#authorization).

### Timeouts

`Client` has no request timeout by default: a request waits for its response, for
cancellation, or for `disconnect()`. Configure client-wide deadlines with
`Client.Configuration.connectTimeout` and `Client.Configuration.requestTimeout`
(see [client.md](client.md#timeouts-and-retries)), or bound a single call with
`RequestHandle.value(timeout:)`:

%include Examples/Snippets/Guides/Troubleshooting.swift timeout

When `value(timeout:)` expires, the client throws `RequestTimeoutError` and
cancels the request on the server: it sends `notifications/cancelled`, or at
2026-07-28 over HTTP closes the request's response stream. The server cancels
the handler's task. For a request with input-required rounds, it cancels the
current round. Calling `await request.cancel(reason:)` directly makes the
waiting call throw `CancellationError`.

Other causes of requests that do not complete:

- A stdio server that writes logs to standard output. The client cannot
  decode those lines and logs `Unexpected message received by client` at
  `warning`.
- `URLSessionConfiguration.timeoutIntervalForRequest` bounds how long the
  server of an HTTP request may stay silent. It is 3,600 seconds in
  `HTTPClientTransport.defaultConfiguration` and 60 seconds in a
  configuration you create, unless you raise it. Whenever the value is 3,600,
  notifications and responses still get 60 seconds. A tool call that is
  silent for longer than the value fails with
  `URLError.timedOut`, whatever `requestTimeout` allows
  (`subscriptions/listen` POSTs and SSE GET streams have a 3,600-second
  minimum, preserving larger finite values). Also,
  `HTTPClientTransport(sessionIDWaitTimeout:)` (default 10 seconds; negative
  values clamp to zero) bounds the wait for session initialization
  (`notifications/initialized` after `initialize`, or a session ID when
  `initialize` is not sent; with a positive timeout, an already in-flight
  `POST notifications/initialized` completes through its response status first,
  while zero opens immediately) after a handshake revision is known. With the default `protocolVersion: nil`, no
  standalone GET task exists during discovery. A raw initialize response does not
  negotiate the transport: direct callers must pass a handshake `protocolVersion:`
  or call `didNegotiate(protocolVersion:)` themselves.
- A custom `URLSessionConfiguration` with the system's per-host connection
  limit (6 on Apple platforms). At 2025-11-25 over HTTP/1.1, concurrent calls
  that each wait for a sampling, elicitation or roots reply hold every
  connection, and the replies cannot be sent. Start from
  `HTTPClientTransport.defaultConfiguration`, or set
  `httpMaximumConnectionsPerHost` above the number of concurrent requests
  plus one.
- Input-required rounds that carry only `requestState` are retried after
  50 ms, doubling up to 250 ms. After `multiRoundTrip.maximumRounds` (10) retries
  the call fails with -32603.
