# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is the official [Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
for the [Model Context Protocol](https://modelcontextprotocol.io/docs/2026-07-28/getting-started/intro) (MCP). The package (`mcp-swift-sdk`)
exposes a single library product, `MCP`, implementing both client and server sides of the protocol
against the [2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25) and 2026-07-28 MCP
specifications. See `README.md`
for full API usage examples (client/server setup, transports, tools/resources/prompts, sampling,
elicitation, OAuth authorization). `ROADMAP.md` "SEP coverage" gives the status of every SEP; a
change that implements a SEP updates its row.

## Common Commands

```bash
swift build -v                          # build the package
swift test -v                           # run the full MCPTests suite
swift test --filter ClientTests         # run one test class
swift test --filter ClientTests/testX   # run one test method

# Conformance suite executables (built by scripts/run-conformance.sh)
swift build --product mcp-everything-client
swift build --product mcp-everything-server

# DocC build; every public declaration needs a doc comment
swift package generate-documentation --target MCP --warnings-as-errors
swift scripts/doc-coverage.swift

# libFuzzer targets in fuzz/ (Linux only), 60 s per target; for longer runs:
# scripts/ci-linux.sh -- scripts/ci/fuzz.sh <seconds per target>
scripts/ci-linux.sh fuzz
```

`Package.swift` requires Swift 6.2.3 tools, the minimum for 1.x; there is no second manifest.

## Architecture

**`Sources/MCP/Base/`** — protocol-level building blocks, transport-agnostic:
- `Messages.swift` defines the generic JSON-RPC envelope (`Request<M>`, `Response<M>`,
  `Message<N>`) keyed by a `Method` protocol with associated `Parameters`/`Result` types.
  New MCP methods are added by defining a type conforming to `Method`, not by extending the
  envelope types.
- `Value.swift` is the dynamic JSON value type used wherever the spec allows arbitrary JSON
  (tool arguments, resource metadata, etc).
- `MCPJSON.swift` holds shared internal JSON encoding, zero-throw parsing, and byte-scanning utilities:
  - `MCPJSON.makeEncoder()` / `makeSortedEncoder()` configure `.withoutEscapingSlashes` so base64,
    URIs, and `_meta` keys avoid `\/` wire bloat and stay on `JSONDecoder`'s fast string path. Use
    these instead of bare `JSONEncoder()` on internal hot paths. `MCPJSON.makeDecoder()` sets
    `MCPJSON.strictJSONKey` so `Value.init(from:)` probes `String` then `Bool` before numeric types
    on strict RFC 8259 JSON without changing lenient decoders such as `Yams.YAMLDecoder`.
  - `Data.firstByteIndex(of:)` provides a `memchr`-backed scan safe for non-zero `startIndex` slices.
  - `TopLevelJSONScanner` and the unified iterative `ValueParser` (`MCPJSON.parseValue`,
    `parseCallToolResult`, `parseCallToolRequest`, `extractTaskID`) avoid redundant full-payload
    parses, speculative `DecodingError` throws, and `Value` round-trips across `Client`, `Server`,
    `HTTPClientTransport`, and `StatelessHTTPServerTransport`. **Invariant:** the fast scanner/parsers
    must never accept JSON that `JSONSerialization`/`JSONDecoder` would reject (they enforce strict
    RFC 3629 UTF-8, surrogate pairs, control bytes, number grammar/overflow, `maxDepth = 512` for
    skipped subtrees, and `Value.maximumCodingDepth = 80` including `enclosingDepth` for decoded
    `Value` trees, returning `nil` on duplicate known keys, escaped keys, or numeric edge cases so
    callers fall back to Foundation). When adding new top-level, `params`, `error`, or `CallTool`
    fields, update `MCPJSON.swift`, `Tests/MCPTests/MCPJSONTests.swift` (differential parity
    against Foundation), and `fuzz/FuzzMCPJSON`.
  - Coupled fast paths to keep in lockstep with their reference implementations:
    `StatelessDirectEncodable` (`SimpleStatelessResult`, `CacheableStatelessResult`, and `Empty` in
    `Messages.swift`, `Tools.swift`, `Resources.swift`, `Prompts.swift`, `Completion.swift`,
    `Discover.swift`, `SkillTypes.swift`, `TaskTypes.swift`) with `StatelessRequests.annotate`;
    `MetaMergingParameters` (`MutableMetaParameters` and `PlainObjectMetaParameters` — conformers of
    `PlainObjectMetaParameters` must **never** encode a `_meta` key of their own) with `mergingMeta`
    (`Messages.swift`); `RawJSONDecodable` (`PendingRequest.swift`, `Tools.swift`) and
    `RawJSONRequestDecodable` (`Messages.swift`, `Tools.swift`, `MCPJSON.swift`) with standard
    `Codable` decoding; `ListTools.Result(value:)` / `Tool(value:)` / `Tool.Annotations(value:)` /
    `Icon(value:)` (`Tools.swift`, `Icon.swift`) with their `Codable` initializers, `CodingKeys`,
    and `Duration.decodeWireMilliseconds`/`decodeCacheScope`; `Server.handleListToolsDirectly` /
    `ToolRegistry.ListCacheKey` (`Server.swift`, `Server+Tools.swift`) sharing
    `Server.postProcessListedTools` with `Server.handleRequest`; and
    `ToolRegistry.Entry.toolInfo` / `Server.ToolInfo` (`Server+Tools.swift`, `Server.swift`) with
    `MCPRequestHeaders.parameters(in:)`.
- `Transport.swift` defines the `Transport` protocol — implementations must be `Actor`s and
  expose `connect()`/`disconnect()`/`send(_:options:)`/`receive()` (an `AsyncThrowingStream<Data, Error>`).
- `Transports/` holds the concrete transports: `StdioTransport`, `HTTPClientTransport`,
  `HTTPServer/{Stateless,Stateful}HTTPServerTransport` (with a request validation pipeline in
  `HTTPRequestValidation.swift`), `InMemoryTransport` (same-process, used heavily in tests), and
  `NetworkTransport` (Apple platforms only, Network.framework).
- `MCPRequestHeaders.swift` implements SEP-2243 (`Mcp-Method`/`Mcp-Name`/`Mcp-Param-*`).
- `Authorization/` implements OAuth 2.1 client-side flows: discovery (RFC 9728/8414), dynamic
  client registration (RFC 7591), PKCE, token endpoint calls, `private_key_jwt` assertions, the
  RFC 7523 jwt-bearer grant (`assertionProvider`, no DCR, no retry), RFC 8693 token exchange
  (`OAuthTokenExchange`), `OAuthConfiguration.enterpriseManaged(...)` (SEP-990) and DPoP
  (`OAuthConfiguration.dpop`, `OAuthDPoP.swift`, any `OAuthSigningKey`). For each POST and GET the
  transport checks the endpoint itself (`https` or loopback `http`), awaits
  `prepare(for:session:)` (proactive renewal; an error fails the request), runs the async
  `requestModifier`, checks the final URL the same way, awaits
  `authorizationHeaders(for:method:)`, then
  sets `Mcp-Session-Id` from its state after those awaits. It passes every response to
  `didReceiveResponse(headers:for:)` (DPoP nonces), and a 401 or 403 to
  `handleChallenge(_:session:)` as an `HTTPAuthorizationChallenge`. `OAuthAuthorizer` keeps its
  state in a `Mutex`, runs challenges through `gate` and storage writes through
  `TokenStore.writes` (`gate` may wait for `writes`, never the reverse), and keys
  `OAuthTokenStorage` by the canonical RFC 8707 resource. Redirects
  (`Transports/HTTPRedirects.swift`): credentials (`Authorization`, `Proxy-Authorization`,
  `Cookie`, `Mcp-Session-Id`) follow a redirect only while the chain stays on the first origin,
  `DPoP` never; with an authorizer a same-origin hop's `Authorization` is the authorizer's or none.
  MCP requests follow only `http`/`https` targets, never remote to loopback, never `https` to
  `http`, and never loopback to non-loopback `http`. On
  Apple platforms each request gets a `DarwinStreamingTaskDelegate` (`Transports/ResponseBody.swift`),
  which handles redirects alongside chunked streaming with bounded backpressure and `ResponseBody.Owner`
  cancellation; on Linux `responseBody(for:streaming:)` follows redirects itself, since corelibs
  drops the body and traps on a late delegate answer.
  This is opt-in — wired in via an `OAuthAuthorizer` passed to `HTTPClientTransport`.
- `Utilities/` holds cross-cutting concerns used by both Client and Server: `Cancellation`,
  `Progress`, `Ping`, and `RequestHandle` (the client's handle on a pending request: id, progress,
  cancellation, and value). Handler contexts are passed explicitly to handlers as
  `Server.HandlerContext` (`Server/HandlerContext.swift`) and `Client.HandlerContext`.

**`Sources/MCP/Client/Client.swift`** — `Client` is an `actor`. Owns the transport, drives
`initialize`/capability negotiation, and dispatches outgoing requests/notifications. Also registers
handlers for the server-initiated request types (sampling, elicitation, roots) since MCP allows
some requests to flow server→client.

**`Sources/MCP/Server/Server.swift`** — `Server` is an `actor`. Owns capability negotiation and
handler registration (`setHandler(for:_:)`). `Tools.swift`, `Resources.swift`, `Prompts.swift`,
`Completion.swift` and `Logging.swift` define the `Method` types and their wire models.
`Configuration.isStrict` controls whether the server rejects requests from a client that hasn't sent
`initialize` yet.

**`conformance/everything-{client,server}`** — two executables (`MCPConformanceClient`, `MCPConformanceServer`)
that implement the "everything" reference client/server used by the
`modelcontextprotocol/conformance` test suite in CI. Not part of the `MCP` library product.

**`Examples/`** — `HelloServer`, `HelloClient`, `HTTPServerExample` and the doc snippet targets
(`*Snippets`, tests in `SnippetTests`). `docs/*.md` and `README.md` are generated from
`docs/src/*.src.md` and `README.src.md` by `swift scripts/weave.swift` (`--check` in CI);
never edit the generated files. `.gitattributes` marks them `linguist-generated` (collapsed in
PR diffs); a new generator adds its output there only when CI proves it matches its source,
while output reviewers need to see (conformance baselines, `interop/RESULTS.md`, and
`Tests/MCPTests/Generated/`) stays unmarked.

**`Tests/MCPTests/`** — one test file per source area; most transport/client/server tests run
against `InMemoryTransport` or `Helpers/MockTransport.swift` rather than real sockets/processes.
Heavy suites (threads, loopback sockets, `URLSession`s) are `.serialized` or concurrency-bounded,
and non-timeout stateless `Client` tests pass `discoveryTimeout: nil` to prevent loaded CI runners
from tripping the 10s `server/discover` fallback (see `AGENTS.md`).

## Protocol versions

`Sources/MCP/Base/Versioning.swift` is the single source of truth:

- `Version.handshake` (newest first) are the revisions served through `initialize`;
  `Version.stateless` (`2026-07-28`) are served per request with `_meta`.
- `Version.supported` (both lists) and `Version.latestHandshake` (2025-11-25, what `initialize`
  requests) are explicit. `latestHandshake` is not `max()`. `Version.negotiate` only ever returns a
  handshake revision. `StatefulHTTPServerTransport` validates against `Version.handshake`.
- `Version.profile(for:)` returns a `ProtocolProfile` (`usesInitializeHandshake`,
  `usesRequestMeta`, `usesResultType`, `usesSessions`, `allowsServerRequests`,
  `usesSubscriptionsListen`, `usesStandardHeaders`, `allowsPrimingEvents`). Code that
  differs per revision reads these flags instead of comparing version strings.

Stateless serving: `Server.handleRequest` classifies each request with
`StatelessRequests.classify` (`Server/StatelessRequests.swift`) from `_meta`; stateless
requests get removed-method/undeclared-capability -32601, `HandlerContext` client fields,
log gating, result annotation (`resultType`, serverInfo, cache hints). `server/discover`
is a default handler. `StatelessHTTPServerTransport` rewrites JSON-RPC ids per exchange,
checks header vs `_meta` version, maps error codes to HTTP status, and streams related
notifications as SSE. Route with `HTTPRequest.statelessProtocolVersion`; the stateful
transport answers such requests with -32022 (handshake versions only).

Client: `Client.Configuration.protocolMode` (`.automatic` default, `.handshake`,
`.stateless(version: v)`); `.automatic` retries once on -32022 and falls back to `initialize` on
other MCP errors; `.stateless(version: v)` never retries. Tests that exercise the handshake pin
`.handshake` (`Tests/MCPTests/Helpers/HandshakeConfiguration.swift`). `send` stamps the `_meta` envelope when
`isStateless`. Request lifecycle: `register` puts a `ResponseSlot` in `pendingRequests` before
`send` returns and `transmit` sends from a task (`unsentRequests`); `withBatch(isolation:body:)`
uses the same path, and its `Batch` registers only while the body runs (`openBatches`).
Handlers run off the receive loop: notification handlers run one at a time on two serial
queues — `progressInboundQueue` for `notifications/progress` and `inboundQueue` for all other
notifications; responses are delivered at once, except that a response waits for queued
progress notifications of its own request (`progressTokens`, `parkedResponses`; requests sent
from a progress handler never wait, via the `handlingNotificationQueue` task-local). The
client handles `notifications/cancelled` and the listen acknowledgement itself in the receive
loop (`handleBuiltIn`). Server-to-client requests run in `incomingRequests` tasks, at most
`maximumConcurrentServerRequests` at once (64 more queued), refused at 2026-07-28 and for a
duplicate id. Cancelling the task that awaits `RequestHandle.value` cancels the request. `HTTPClientTransport` takes `MCP-Protocol-Version` from the message `_meta`,
delivers JSON-RPC error bodies of non-2xx replies, and `didNegotiate(protocolVersion:)` at
2026-07-28 drops the session and GET stream. `Client` and `Server` reach transport features only
through `Transport` hooks (`didNegotiate`, `abandonRequest`, `authorizationEnd`, `prepare`,
`isSessionless`, `httpRequest`, forwarded by `TransportWrapper`; plus `consumesHTTPHeaders` /
`HeaderlessTransport`, which `TransportWrapper` intentionally does not forward so wrappers still
observe outgoing SEP-2243 headers), never by downcasting; wrappers adopt `TransportWrapper`. A handshake POST stream that ends before its response is resumed
with a GET carrying that stream's own `Last-Event-ID` (-32603 when it cannot be); at
2026-07-28 it fails at once. `HTTPClientTransport.defaultConfiguration` allows 64
connections per host: server-to-client replies need a connection while each call holds
one. The conformance client picks the mode from `MCP_CONFORMANCE_PROTOCOL_VERSION`.

Request headers (SEP-2243): `MCPRequestHeaders` (`Base/Transports/MCPRequestHeaders.swift`,
internal) holds the codec and `x-mcp-header` rules; the public surface is `HTTPHeaderName` and
`Tool.HeaderParameter`. `Client` computes `Mcp-Method`/`Mcp-Name` and `Mcp-Param-*` (from tool
schemas cached on `tools/list`) into `TransportSendOptions.headers` when the version's profile
`usesStandardHeaders`, and `HTTPClientTransport` forwards them. `StatelessHTTPServerTransport`
checks `Mcp-Method`/`Mcp-Name`; `Server` checks `Mcp-Param-*` against the `tools/list` handler's
schema and drops tools with invalid annotations at stateless. Stateless HTTP tests must
send these headers (the `statelessRequest` test helper derives them).

Listen streams (SEP-2575): `Server.serveListen` is the built-in `subscriptions/listen`
handler (`listeners` registry; ack first; events from `notify`, which sends list-changed and
resource-updated notifications on the connection only for initialize sessions).
`setSubscriptionAuthorizer` narrows or refuses filters; `notify(_:where:)` targets callers;
`maximumSubscriptionStreams` / `maximumSubscriptionsPerStream` cap streams and, separately, resource URIs and task IDs per stream.
`StatelessHTTPServerTransport` restores the client id in `subscriptionId`, cancels a request
whose SSE consumer goes away, refuses listen without SSE (406) and sends `: keep-alive`
comments. `Client.listen(for:)` returns a `Subscription`; the client keeps one background
stream (`refreshNotificationStream`) for list-changed handlers and `subscribeToResource` URIs,
replaced after the successor's ack and reopened with backoff when it fails.

Other 2026-07-28 foundations: `MCPError` has `data` plus `resourceNotFound(uri:)`
(-32602), `headerMismatch` (-32020), `missingRequiredClientCapabilities` (-32021),
`unsupportedProtocolVersion` (-32022); `Request.meta` / `Message.meta` merge into
`params._meta` (`MetaKey` + typed `Metadata` accessors in `MetaKeys.swift`);
`extensions`/`experimental` on both capability structs; `ResultType`, `CacheScope`,
`CacheableResult` (`Results.swift`). Golden wire tests use `Tests/MCPTests/Helpers/WireExchange.swift`.

## Conformance: the baseline ratchet

`scripts/run-conformance.sh` is the single entry point for CI and developer machines. It
runs `@modelcontextprotocol/conformance` pinned exactly to `0.2.0-alpha.12` (2026-07-28 exists
only in the `0.2.0-alpha.*` line). The harness and its dependency tree are locked by
`scripts/conformance-harness/package-lock.json` and installed with `npm ci` into
`.build/conformance-harness`; `CONFORMANCE_PKG` runs another version through `npx`. To bypass
a private npm registry, `export npm_config_registry=https://registry.npmjs.org`.

```bash
scripts/run-conformance.sh --spec-version 2025-11-25   # stateful handshake wire
scripts/run-conformance.sh --spec-version 2026-07-28   # stateless per-request _meta wire
scripts/run-conformance.sh                             # bare leg, harness default wire
scripts/run-conformance.sh --requirements 2026-07-28   # tier score (frozen requirement set)
```

Flags: `--mode client|server|both`, `--update-baseline`, `--bin-path <dir>` (skip `swift build`;
use `$(swift build --show-bin-path)`), `--port`, `--output-dir` (default `.build/conformance`),
`--solo-attempts` (re-run unexpected failures alone before failing).

### Legs and baselines

Every leg runs `--suite all`, which includes `pending` and `draft` scenarios.

| Leg | Baseline |
|---|---|
| `--spec-version 2025-11-25` | `conformance/baseline.2025-11-25.yml` |
| `--spec-version 2026-07-28` | `conformance/baseline.2026-07-28.yml` |
| bare (default wire) | `conformance/baseline.yml`; the only leg that reaches extension scenarios (`tasks-*`, the skills `sep-2640-*` and the `auth/` extensions) |
| `--requirements <rev>` | none; scores the frozen set `conformance tier-check` uses |

Baselines are generated, not hand-edited (`--update-baseline`, via
`scripts/conformance-baseline.mjs`). Entries are `<scenario>:<check-id>` (no space after the
colon), or a bare `<scenario>` for a scenario that failed without producing a failing check.

The harness fails a run on an **unexpected failure** (unlisted) and on a **stale entry**
(listed but now passing). `WARNING` counts as a failure; `SKIPPED` and `INFO` do not. Fixing
conformance therefore forces a baseline regeneration in the same change, and entries only go
down.

The tier score passes a scenario when it has at least one `SUCCESS` and no `FAILURE` check
(`scripts/conformance-score.mjs`). Tier 1 needs 100% for every claimed revision.

Since alpha.11 every scenario carries a `wire-schema-valid` check: every message the SDK sends
is validated against the negotiated revision's JSON schema. alpha.12 validates a
`resultType: "task"` result only as a generic result (not against `CallToolResult`), gives
server scenarios a 30 s timeout, and adds the skills scenarios (`sep-2640-*`, default leg; a
scenario SKIPs when its fixture does not declare `io.modelcontextprotocol/skills`).

## The 2026-07-28 upgrade

2026-07-28 is brutally breaking. It removes the `initialize`/`notifications/initialized`
handshake, `Mcp-Session-Id`, `ping`, `logging/setLevel`,
`resources/subscribe`/`unsubscribe`, SSE resumability (`Last-Event-ID`), the HTTP GET
endpoint, and all server-initiated requests. It adds `server/discover`,
`subscriptions/listen`, a required `resultType` on every result, `CacheableResult`
(`timeToLive`/`cacheScope`), per-request `_meta` protocol version and capabilities, and
renumbered error codes.

The SDK stays dual-era: a request carrying `io.modelcontextprotocol/protocolVersion` in
`_meta` is served at 2026-07-28; anything else uses the legacy handshake.

## Multi round-trip requests (SEP-2322)

`tools/call`, `prompts/get` and `resources/read` handlers may return
`.inputRequired(.requests(requests, requestState: ...))`.
- Server (`serveRoundTrips` in Server.swift): seals and verifies `requestState` at stateless
  (`RequestStateBoundary`, AES-GCM, failure -32602). It rejects content + input (-32603) and
  undeclared capabilities (-32021). For handshake clients it bridges by sending the requests
  itself, up to 10 rounds.
- Client: `send(_:)` loops through `resolveInputRequests` with the registered
  sampling/elicitation/roots handlers (`Configuration.multiRoundTrip`).

## Tasks (SEP-1686, SEP-2663)

One model, two wire forms (`design/tasks.md`): v1 at 2025-11-25 (`task` param, `tasks/result`,
`tasks/list`) and v2, the `io.modelcontextprotocol/tasks` extension at 2026-07-28 (server
decides, outcome inlined in `tasks/get`, `tasks/update`). `Base/TaskTypes.swift` has the wire
types; `TaskSnapshot`'s internal `generation` picks the encoding.
- Server: `serveTasks(with: manager)`; a `tools/call` handler returns `context.runAsTask { task in ... }`.
  `Server/TaskManager.swift`: `TaskManager` (work, limits, principal, input exchanges, ordered
  observers) over a `TaskStore`. `Server.taskRuntime` reads `execution.taskSupport` from the
  `tools/list` handler (`ToolInfo`, one pass per call) and refuses before the handler (-32601 v1, -32021
  v2). Capabilities are derived (`advertisedCapabilities`); `execution` is stripped except at
  2025-11-25. v1 `tasks/result` delivers input on its own stream with related-task `_meta`.
- Client: `Configuration.tasks` (`nil` = no tasks); `callTool` drives a task
  (`ClientTasks.swift`, `TaskHandle`); v1 augmentation from `toolTaskSupport`.
- Tests: `Tests/MCPTests/TaskTests.swift`; the default conformance leg's `tasks-*` scenarios;
  the interop `tasks` profile (Swift and TypeScript at 2025-11-25).

## Skills (SEP-2640)

`io.modelcontextprotocol/skills` (`design/skills.md`). `Base/SkillFrontmatter.swift` (internal)
extracts and parses `SKILL.md` frontmatter with Yams, converting the node tree itself with the
YAML 1.2 core schema the harness's `yaml` npm package uses (`.yaml11` opt-in), on a 16 MiB-stack
thread (Yams recursion), bounded (64 KiB, 10,000 nodes). `scripts/frontmatter-corpus.mjs`
regenerates `Tests/MCPTests/Generated/FrontmatterCorpus.swift` from the harness install;
`fuzz/FuzzFrontmatter`. `Base/SkillTypes.swift`: `Skill`, `SkillResource`, `ListSkills`,
`GetSkill`, `ReadResourceDirectory`, `SkillsExtensionSettings`.
- Server (`Server/Skills.swift`): `serveSkills(from: catalog)`; `SkillCatalog` protocol;
  `SkillPackage` (validated, digests); `InMemorySkillCatalog`. `Server.skillResources`
  answers `resources/read` of skill files before the app's handler and merges `resources/list`
  (first page: the app's and the catalog's; `SkillListingCursor` carries both). Gating in `StatelessRequests.isDeclared`; cache hints via
  `cacheableMethods`.
- Client (`Client/ClientSkills.swift`): `listSkills`, `getSkill`, `readResourceDirectory`,
  `loadSkill` (size, digest, frontmatter; `SkillVerificationError`), `LoadedSkill.read`.
- Fixtures: everything-server serves `pdf-processing` and `acme/billing/refunds`;
  everything-client lists (`no-prefetch`) or loads (`verify-*`). Default leg only.

## Server Cards (SEP-2127)

Outside the protocol (`design/server_cards.md`), pinned to `modelcontextprotocol/ext-server-card`
at `526201bb`. `Base/ServerCard.swift`: `ServerCard` (the document, `validate()`, `fetch`,
`url(forEndpoint:)`, `Remote.url(resolving:)`, `mismatches(with:)`), `ServerCardError`.
`HTTPServer/ServerCardResponder.swift` answers `<endpoint>/server-card` (ETag, 304, HEAD,
CORS preflight); the stateless transport passes its 304, the stateful one runs validators for
other methods. `scripts/server-card-examples.mjs` regenerates
`Tests/MCPTests/Generated/ServerCardExamples.swift`. `Examples/http-server` serves a card.

## MCP Apps (SEP-1865)

`io.modelcontextprotocol/ui` (`design/apps.md`), pinned to `modelcontextprotocol/ext-apps` at
`v2.0.4` (`7af9a75d`, draft text). `Base/AppTypes.swift`: `ExtensionID.ui`,
`UIExtensionSettings`, `UIResourceMetadata` (`CSP.contentSecurityPolicy`, `restrictiveDefault`, `Permissions`),
`UIToolMetadata`; accessors `Tool.ui` (reads the flat `ui/resourceUri`, never writes it),
`Resource.ui`, `Resource.Content.ui`, `Client.Capabilities.ui`. `Server/Apps.swift`:
`UIResource`, `serveAppResources`, `HandlerContext.clientUISettings`. Views and skills share
`Server/BuiltInResources.swift` (ordered sources before the app's handler, one
`mcp-resources:` listing cursor). `Client/ClientApps.swift`: `readAppResource(uri:listing:)`
(content `_meta.ui` over the listing's). No View-Host bridge (ROADMAP "Planned").

## Interop

`scripts/run-interop.sh [--update-results | --check]` runs the Swift, Go and Python SDKs' clients and
servers against each other (profiles basic, advanced, connect, session, tasks, apps), in both eras, over
HTTP and stdio, and writes `.build/interop/report.md` (`--update-results` copies it to
`interop/RESULTS.md`; `--check` fails when the result rows differ from it, via
`interop/report.py --expect`). The other SDKs are pinned releases: `interop/go-client/go.mod`,
`interop/python-client/requirements.in` (hashed lock `requirements.txt`, example servers
checked against `examples.sha256`) and `interop/ts-client/package.json` (`npm ci` from
`package-lock.json`); no local checkouts. The TypeScript SDK (2025-11-25 only) runs the tasks
and apps profiles: `ts-client/client.mjs` and a server, `ts-client/server.mjs`, on its SEP-1686
runtime and the `ext-apps` 1.7.5 server helpers; the Swift fixture is
`conformance/everything-server/Apps.swift`. The drivers in `interop/{swift-client,go-client,python-client,ts-client}` take the same
flags and checks; keep them in step. Findings: `interop/README.md`.

## CI

One job list, two runners. `scripts/ci/jobs` lists every job as
`<id> <gate|advisory> <script> [args]`; `scripts/ci/<script>.sh` is the job (`build-test`,
`docs`, `api-breakage`, `fuzz`, `conformance-scripts`, `conformance` (flags of
run-conformance.sh), `interop`, `apple-platform`). `scripts/ci/run-jobs.sh
[--gate|--advisory] [--strict] [--timeout m] [id-regex...]` runs a selection and prints a
summary. Add or change a job there, not in a runner.

- **GitHub Actions** (`.github/workflows/ci.yml`): Linux jobs use
  `swift:6.2-rhel-ubi9` and `swift:6.2-noble`.
- **Desk**: `scripts/ci/run-jobs.sh` on macOS; `scripts/ci-linux.sh <job>|all|--shell` on Linux
  through Apple's `container` (`brew install container && container system start`).
  `scripts/ci/deps-linux.sh` installs Node, Go, uv and ps (dnf or apt) into a derived image;
  `/w/.build` is a named volume (`--build-volume`, `--seed-from`), the package caches a
  directory on the Mac; `--session` keeps a container up between runs, `--source` runs another
  worktree, `-- <command>` any command; results go to `.build/linux/<image>-<arch>/`
  (`.build/linux/<volume>/` with another `--build-volume`);
  `--job-timeout` (default 30 min) stops a hung job.

Linux and macOS pass the same jobs: baselines and `interop/RESULTS.md` are shared, and every
job gates on both (`advisory` exists for a known Linux-only failure; none today).
`HTTPClientTransport` has one code path: `ResponseBody` (a per-task
`DarwinStreamingTaskDelegate` with watermark backpressure on Apple platforms, a
`StreamingSessionDelegate` data task on swift-corelibs-foundation) and the
internal `ServerSentEventParser`. On Linux, `URLProtocol` mocks see
`httpAdditionalHeaders` because the SDK copies them into the request
(`addingAdditionalHeaders(of:)`), and a mock must not call its client after `stopLoading()`
(corelibs traps). What differs by design is in `design/linux.md`.

Other Apple platforms: `scripts/ci/apple-platform.sh <iOS|tvOS|watchOS|visionOS|macCatalyst>
[<simulator id>]` runs `xcodebuild build-for-testing` of the `mcp-swift-sdk-Package` scheme
(every target, test bundles included) for the device SDK unsigned, pre-boots the first simulator
`-showdestinations` offers while running `build-for-testing` for it, waits for `simctl bootstatus -b`,
and runs `test-without-building` with `-enableCodeCoverage NO` (result bundle
`.build/apple/<platform>/`).
Only `apple-ios` is a job (and a `ci.yml` matrix entry); another platform is one more line
in each. Conformance and interop do not run there: the harnesses start fixtures as host
processes. `Process` does not exist on iOS, tvOS, watchOS or visionOS (Mac Catalyst is
`os(iOS)`): code that starts one sits behind
`#if !(os(iOS) || os(tvOS) || os(watchOS) || os(visionOS))` and the executables only compile
there. The job passes and says so on Linux, as `fuzz` does on macOS, and on a Mac whose Xcode
lacks the platform's SDK or simulator runtime unless `CI` is set (GitHub Actions sets it), where
it fails.

## Conformance fixtures

`conformance/everything-{client,server}` build `mcp-everything-client` and
`mcp-everything-server`. The server listens on port 3001 (`--port` to override) at
`/mcp`. These exist only to be driven by the harness; keep them faithful to the SDK's
real API rather than special-casing them to pass a scenario.
