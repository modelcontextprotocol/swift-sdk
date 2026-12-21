# Threat model

What the SDK defends against, where, and what it leaves to the application. Report
vulnerabilities as described in [SECURITY.md](../SECURITY.md).

## Trust boundaries

| Boundary | Untrusted side | Trusted side |
|---|---|---|
| HTTP server transports | any HTTP client that reaches the endpoint | the application's handlers |
| `Server` | the peer's JSON-RPC messages, `_meta`, `requestState` | the handlers and their configuration |
| `Client` | the server's responses, notifications and server-to-client requests | the application and its sampling, elicitation and roots handlers |
| OAuth client | the MCP server, its metadata, and every URL it names | the configured authorization server, endpoints and credentials |
| stdio, in-memory, `NetworkTransport` | none: the peer owns the connection | |
| `XPCTransport` / `XPCTransport.Listener` | any local process able to reach the XPC service, Mach service, or brokered endpoint | the application's handlers and `PeerRequirement` / `AdmissionCheck` policy |

Even so, stdio and `NetworkTransport` bound one unfinished message to their
`maximumMessageLength` (16 MiB by default), plus at most one read. Passing `Int.max`
removes this bound. Complete messages are still queued for the reader without a limit.

For XPC (`XPCTransport` and `XPCTransport.Listener`, Apple platforms whose SDK exports `XPC` via `#if canImport(XPC)`: macOS, Mac Catalyst, iOS, tvOS, watchOS, and visionOS):

- **Peer authentication (`PeerRequirement`)**: A Mach service advertised in a `launchd.plist` is reachable by other local processes in the same Mach bootstrap namespace unless restricted. Both `XPCTransport.Listener(machServiceName:peerRequirement:)` and `XPCTransport(machServiceName:peerRequirement:)` require `peerRequirement:` explicitly (such as `.sameTeam()`, `.platformCode()`, entitlement checks, lightweight code requirements, or macOS code-signing requirements); without `PeerRequirement`, any process that can look up or register the Mach service name can connect and send messages. The kernel supplies each peer's immutable Mach audit token while `libxpc` evaluates `PeerRequirement` in user space inside the receiving process. Note the `libxpc` enforcement asymmetry: listeners verify incoming peers during check-in and silently drop unauthorized peers before any bytes reach `Server` (the rejected client observes `MCPError.connectionClosed`), whereas client-side `PeerRequirement` is evaluated by `libxpc` when receiving a message back from the server (surfacing `XPCTransportError.Reason.peerRequirementRejected`)—so clients must not place secrets in their first outgoing message before receiving a verified reply, and should bound `connect()` with a timeout.
- **Caller identity (`PeerIdentity`)**: Combine `PeerRequirement` with `transport.peerIdentity` inside `Server.AdmissionCheck` and `PrincipalResolver` for effective UID/GID policy. Process identifiers (`processIdentifier`) are recycled by Darwin after a process exits and are `nil` on platforms where `xpc_connection_get_pid` is unavailable (iOS, iPadOS, Mac Catalyst, tvOS, watchOS, and visionOS); treat `processIdentifier` as diagnostic/logging metadata only—never for code-signing, binary-path, or privilege checks.
- **Pre-copy message size bound and queueing**: `XPCTransport` checks `xpc_data_get_length` against `maximumMessageLength` (16 MiB by default) before allocating or copying payload bytes into Swift `Data`, synchronously cancelling the connection on oversized or malformed frames so trailing frames are not buffered. `XPCTransport.Listener` caps buffered and in-flight unaccepted peers at `maximumPendingPeers` (64 by default, plus any actively waiting consumers), cancelling the newest incoming connection immediately without allocating a per-peer queue while no consumer is awaiting the accept stream. Buffered peers remain counted toward `maximumPendingPeers` even if the remote peer exits before the stream is drained, and any peer admitted by `peerRequirement` (or any local process when `peerRequirement` is `nil`) can fill the backlog—so listeners exposed on shared Mach services should pair a tight `peerRequirement` with prompt draining of the accept stream. Complete valid messages are queued for the reader without a count limit (matching `StdioTransport` and `NetworkTransport`), and applications exposing shared Mach services should also bound active peer `Server` instances. Bundled `.xpc` services using `XPCTransport.Listener.runService` are scoped by `launchd` to their host app's bootstrap namespace, pre-validate `peerRequirement` against `libxpc` at startup, and cap concurrent peer tasks and XPC transactions at `maximumConcurrentPeers` (64 by default), cancelling excess incoming connections immediately without allocating a per-peer queue or transaction.
- **Fail-closed interruption**: `XPC_ERROR_CONNECTION_INTERRUPTED`, `XPC_ERROR_CONNECTION_INVALID`, and `XPC_ERROR_TERMINATION_IMMINENT` terminate the transport with `MCPError.connectionClosed` so session state never silently diverges if a remote XPC service restarts.

The SDK assumes that the host's HTTP framework terminates TLS, and that a server's adapter
cancels the request task when its client disconnects (`docs/server.md`).

## Adversaries

- **A hostile client** of an HTTP server: forged headers, malformed or oversized bodies, replayed
  or forged `requestState`, a session or subscription it should not reach, request floods.
- **A hostile or compromised MCP server** facing a client: malformed SSE, endless streams,
  server-to-client request floods, `inputRequests` amplification, error bodies built to hang a
  request, OAuth metadata that points credentials at another host or an internal address.
- **A web page in the user's browser** (DNS rebinding, cross-origin POSTs) against a local server.

Out of scope: a compromised host process, the application's own handlers, the network below TLS,
and side channels other than the `requestState` principal tag (compared in constant time).

## Server side

**Request validation.** For POST, the transports classify the body to identify `initialize`
before running validators, and both extract the request ID, so error responses echo it, also
after `disconnect()`. Validator rejections take precedence over parse errors. For unsupported
HTTP methods, validator responses with status 2xx, 304, 400 with an authentication challenge,
401, 403, 405, 421, 500 or 503 take precedence over a transport-generated 405. Validator responses never carry
`Mcp-Session-Id`; transport-owned errors echo it only when the request carried the same ID.
A request whose session is created, or dropped by a refused `initialize`, while its validators
suspend is validated again, and none reaches a terminated session.
`OriginValidator.localhost()`, the default, refuses a `Host` that is not a loopback host (421) and an
`Origin` that is not a loopback origin (403): the defense against DNS rebinding and cross-origin
POSTs. A deployed server replaces it with its own hosts and origins. `AcceptHeaderValidator`, `ContentTypeValidator` and `ProtocolVersionValidator` reject what
the transport would misread. The stateful transport adds `SessionValidator`. Authorization is
opt-in: `BearerTokenValidator` and `ProtectedResourceMetadataResponder`.

**Era confusion.** A request with a 2026-07-28 `_meta` version cannot bypass `admissionCheck`:
the check runs in the dispatcher before `initialize` (including custom handlers), every 2026-07-28
request, every sessionless handshake request, and any handshake request received before the session
is initialized. The stateless transport answers a header that differs from
`_meta` with -32020. Methods removed at 2026-07-28 are -32601 there, so a stateless request cannot change
per-connection state ([stateless.md](stateless.md)).

**Cross-client isolation.** `StatelessHTTPServerTransport` replaces each request id with
`mcp-http-<uuid>` and restores it on the way out, so a client cannot address another's response,
cancellation or listen stream. `setSubscriptionAuthorizer` narrows or refuses a listen filter, and
`notify(_:where:)` targets callers ([subscriptions.md](subscriptions.md)).
`StatefulHTTPServerTransport(sessionPrincipal:)` binds a session to the principal of its
`initialize`. A request from another principal, including a stream resumption with
`Last-Event-ID`, and any second `initialize` on a bound session get the 404 of an unknown session.
A bound session's ID is echoed only to a request that passed that check, also once the session has
ended. A refused `initialize` closes the dropped session's streams and forgets its stored events. Without it, a session ID is a bearer credential.

**`requestState`.** Sealed with AES-GCM under a random nonce; the key id and version prefix are
authenticated. It is bound to the method, the name or URI, a hash of the arguments, the audience
and, when `principal` is set, the caller. It expires after `timeToLive` (600 s), and `consume`
makes it single-use. Any failure is the same -32602 ([mrtr.md](mrtr.md)). Without `principal`,
state sealed for one user verifies for another.

**`Mcp-Param-*` headers.** Header names are restricted to RFC 9110 token characters; values outside
printable ASCII are base64-wrapped and strictly decoded. Validation fails closed when the tool's
schema cannot be resolved. Tool schemas are cached per `tools/list` handler
([request_headers.md](request_headers.md)).

**Resource bounds.**

| What | Bound |
|---|---|
| Messages buffered per stateless exchange | 1,024 (internal stateless exchange bound) |
| Replay store per stateful session | 1000 events and 16 MiB (`eventStoreCapacity`, `eventStoreByteCapacity`) |
| Listen streams per server, URIs/task IDs per stream | `maximumSubscriptionStreams` (1000), `maximumSubscriptionsPerStream` (256), 4096-byte URIs |
| Listen streams per principal | `maximumSubscriptionStreamsPerPrincipal` (100), with `setSubscriptionPrincipal(_:)` |
| `x-mcp-header` annotations, schema depth | 64, 32 |
| `tools/list` pages read to resolve a schema | 100 |
| Bridged multi round-trip rounds | 10 |

The transports do not bound request bodies, the number of sessions, or idle time: the HTTP
framework does. `Examples/http-server` shows a body limit (4 MiB) and a session cap (100).

After disconnect, both HTTP server transports still run validators and responders first,
so an unauthenticated or cross-origin caller gets the same 401/403/421 from a stopped
transport as from a live one; only a request they accept learns the transport stopped. Stateful keep-alive
comments share each live stream's 1,024-chunk buffer and are not stored for replay; a slow
consumer still causes stream detachment when that bound is reached.

## Client side

**Server-to-client requests.** At most `maximumConcurrentServerRequests` (4) run at once and 64 more
are queued; the rest, a duplicate in-flight id, and any such request at 2026-07-28 are refused.
`cancelRequest` and `disconnect` cancel them.

**Multi round-trip.** At most `maximumRounds` (10) rounds and `maximumInputRequests` (16) input requests per
round. Cancelling the call cancels the round in progress.

**HTTP responses.** An SSE line or event data over `maximumMessageLength` fails the stream,
and an `application/json` response body over it fails its request. The default is 16 MiB;
callers can raise it or pass `Int.max` for no limit. Peer-error bodies on 4xx responses
have an additional 1 MiB ceiling. A server's `retry:` is clamped to 10 ms ... 60 s
and reconnects back off to 60 s. A handshake POST stream is resumed at most 10 consecutive times
without progress (tracked over a 2,048-event-ID digest window) and 1,000 times total. Standalone SSE
GETs, resumption GETs, and `subscriptions/listen` POSTs use an idle timeout of at least 3,600 s
(preserving larger finite `timeoutIntervalForRequest` values). A non-2xx
reply is delivered as a JSON-RPC error only when its id matches the request; a
`result` in a non-2xx reply is never delivered. `discoveryTimeout` (10 s) bounds `server/discover`.
Other requests have no default timeout; cancel the awaiting task.

## OAuth client

See [auth.md](auth.md). In short:

- Apple Keychain token storage is this-device-only: not synced, not migrated by backups.
  The store never logs tokens.
- The MCP endpoint, discovery URLs and authorization server endpoints must be HTTPS or loopback
  HTTP. `HTTPClientTransport` checks the MCP endpoint itself, before it calls its authorizer, and
  the final URL of each request after its `requestModifier`, so neither a custom
  `HTTPClientAuthorizer` nor a modifier can send a token in the clear. URLs a server names are refused when their
  host is a private, link-local or reserved IP literal, in any spelling (`isPrivateIPHost` parses
  with `inet_pton`), and when their host is loopback (`OAuthURLPolicy.isLoopbackHost`) unless
  the server that named them is on loopback too. URLs set in `endpointOverrides` may be on
  loopback.
- Discovery follows redirects only to URLs that pass the same checks; token, registration and
  exchange requests follow none (`OAuthRedirectGuard`, on every platform).
- MCP requests follow redirects to `http` and `https` URLs only (`HTTPRedirect.refusal(of:from:)`),
  never to a loopback or unspecified host (`localhost`, `*.localhost`, `127.0.0.0/8`, `0.0.0.0/8`,
  `::1`, `::`, including non-canonical IPv4 spellings and IPv4-embedded IPv6 forms) from a remote
  host, and never from `https` to `http` (loopback included), so a request sent over TLS and any
  307 or 308 body are not resent without it. A redirect from a loopback or unspecified host to
  `http` on a host that is not a canonical loopback host (`localhost`, `127.0.0.1`, `::1`) is
  refused too, so a request that stayed on this machine isn't sent off it in clear text. A request
  whose endpoint is `http` on a remote host already goes out in clear text, and its redirects to
  remote `http` may too. OAuth discovery and server card redirects are stricter
  (`OAuthRedirectGuard`): `https`, or loopback `http` from loopback `http`, and no private
  addresses. `Authorization`, `Proxy-Authorization`, `Cookie` and `Mcp-Session-Id` go to the first
  request's origin only, and not after a hop through another origin; with an authorizer, a
  same-origin hop's `Authorization` is the authorizer's for its URL or none, never the first
  request's, nor the one a `requestModifier` or the configuration set; `DPoP` goes on no redirect;
  credentials in the configuration's `httpAdditionalHeaders` are moved onto each request so the
  same rule covers them (`HTTPRedirect`, `HTTPClientRedirects`, `URLSession.oauthData`,
  `ServerCard.fetch`). A 401 or 403 reached without credentials fails with
  `protectedResourceMismatch` and never reaches the authorizer. Redirects of MCP requests to RFC
  1918 and other private non-loopback addresses remain allowed by design so clients can talk to
  MCP servers on private networks.
- Authorization server metadata whose `issuer` differs from the candidate is refused. A refresh
  token is sent only to the server that issued it; a token whose server is unknown is not
  refreshed at one chosen by discovery.
- PKCE with S256 and a checked `state` on the authorization code grant.
- A JWT bearer assertion goes to a token endpoint the application configured. A discovered one
  needs `allowsDiscoveredAuthorizationServer`, and the assertion's `aud` must then name it.
- Challenges and proactive renewals run one at a time, storage writes run one at a time with
  compare-then-clear, and the authorizer's state is behind a `Mutex`. Tokens are kept per
  resource (the RFC 8707 `resource` they were requested for), and a token is attached only to a
  URL its resource covers. A challenge's description names no header value and no token.

Host names are not resolved, so a name that resolves to an internal address is not caught.

## Testing

- Unit and wire tests cover each bound and refusal above.
- `fuzz/` runs libFuzzer with AddressSanitizer on wire decoding, the SSE parser and both HTTP
  server transports. The HTTP targets also check that every server is released after its input
  (CONTRIBUTING.md, "Fuzzing").
- The conformance suite's security scenarios (`auth/*`, DNS rebinding) run in CI.
