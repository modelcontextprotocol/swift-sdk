# Quick start

This guide installs the SDK, builds a stdio server with one tool and a client
that calls it, and then serves the same tool over HTTP. Every code block comes
from a compiled example in [`Examples/`](../Examples).

## Installation

The package requires Swift 6.2.3 or later (Xcode 26.2 or later). The minimum
platforms are macOS 15, iOS 18, Mac Catalyst 18,
watchOS 11, tvOS 18 and visionOS 2; for older deployment targets, stay on
0.12 ([platform policy](../VERSIONING.md#platforms)). On Linux, the stdio
transport needs glibc or musl.

Add the package and the `MCP` product to `Package.swift`. Releases follow
Semantic Versioning ([VERSIONING.md](../VERSIONING.md)): depend on a release
with `.upToNextMajor(from:)`, or use `branch:` to track a branch:

```swift
dependencies: [
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", .upToNextMajor(from: "1.0.0"))
],
targets: [
    .executableTarget(
        name: "MyServer",
        dependencies: [.product(name: "MCP", package: "swift-sdk")]
    )
]
```

The library depends on swift-system, swift-log, swift-crypto and Yams.

### Linux and package traits

The package declares one default-enabled SwiftPM trait, `HTTPClient`, which
provides the `URLSession` / `FoundationNetworking`-backed client features:
`HTTPClientTransport`, OAuth 2.1 client authorization (`OAuthAuthorizer`,
`OAuthConfiguration`, and related flows), and `ServerCard.fetch`.

On glibc Linux, `FoundationNetworking` links dynamically against `libcurl`
(`libcurl.so.4`), even when building with `--static-swift-stdlib`. In default
builds, ensure `libcurl` is installed in the runtime image (for example
`libcurl4` on Debian/Ubuntu or `libcurl` on RHEL), or cross-compile with the
Static Linux SDK (musl), which links `libcurl` statically.

For server-only or stdio-only packages that do not need `HTTPClientTransport`,
OAuth client flows, or `ServerCard.fetch`, disable the default trait:

```swift
dependencies: [
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.1.0", traits: [])
]
```

Disabling `HTTPClient` removes `HTTPClientTransport`, OAuth 2.1 client flows,
and `ServerCard.fetch` on all platforms (including Apple platforms); on Linux it
also omits `FoundationNetworking` and drops the `libcurl` runtime dependency.
With `traits: []`, `import MCP` still provides `Server`, `Client`,
`StdioTransport`, `InMemoryTransport`, `NetworkTransport` (on Apple platforms),
`StatelessHTTPServerTransport`, `StatefulHTTPServerTransport`, server-side
OAuth validation (`BearerTokenValidator`, `ProtectedResourceMetadataResponder`),
and `ServerCard` / `ServerCardResponder`.

Under [SE-0450 trait unification](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0450-swiftpm-package-traits.md#trait-unification),
a dependency declared without `traits:` enables the package's default traits,
and SwiftPM takes the union of enabled traits across the entire dependency
graph. An application's `traits: []` is therefore undone if any other package in
its graph depends on `swift-sdk` without `traits: []`. Libraries built on `MCP`
that do not need the HTTP client should declare `traits: []` so the final
application keeps the choice.

## A stdio server

A `Server` holds the server's name, version, and registered features. This
server registers a `greet` tool and runs over standard input and output until
standard input closes
([`Examples/hello-server/main.swift`](../Examples/hello-server/main.swift)):

%include Examples/hello-server/main.swift hello-server

- `capabilities:` is optional: omitting it (`Server(name:version:)`) derives
  capabilities automatically from the features and handlers you register (here
  `tools` with `listChanged: true`). Pass `capabilities:` explicitly when you
  want to override derivation, declare custom `extensions`, or pass `[]`. See
  [server.md](server.md#capabilities-and-extensions).
- `addTool` registers a tool for both `tools/list` and `tools/call` (with
  overloads for typed `Decodable` arguments and `Encodable` structured output),
  alongside `addPrompt`, `addResource`, `addResourceTemplate`, and
  `addCompletion`. For custom pagination, dynamic catalogs, or low-level method
  dispatch, use `setHandler(for:_:)` (see [server.md](server.md#tools)).
- Throwing an `MCPError` sends a JSON-RPC error. A tool failure that the model
  should see is a result with `isError: true` (`.error(...)`) instead; see [server.md](server.md#errors-and-iserror).
- `start(transport:)` connects the transport and returns. The server handles
  messages in a background task; `waitUntilFinished()` waits until that task
  ends, and throws when reading standard input failed, so the server exits
  with status 1.
- The server serves both protocol eras: `initialize` clients and stateless
  2026-07-28 clients. See [protocol_versions.md](protocol_versions.md).

A stdio server must not write anything else to standard output. Log to
standard error; see [troubleshooting.md](troubleshooting.md).

## A stdio client

A client usually starts the server as a subprocess and talks to it through
pipes. `StdioTransport` takes the two file descriptors to use
([`Examples/hello-client/main.swift`](../Examples/hello-client/main.swift)).
First, start the server:

%include Examples/hello-client/main.swift hello-client-spawn

Then connect, list the tools and call `greet`:

%include Examples/hello-client/main.swift hello-client

- `connect(transport:)` opens the protocol connection. With the default
  configuration it sends `server/discover` and connects at 2026-07-28. A
  server that does not serve 2026-07-28 gets `initialize` and
  `notifications/initialized` instead.
- `listTools()` and `callTool(name:arguments:meta:)` return the request's
  result: `ListTools.Result` and `CallTool.Result`. See [client.md](client.md).
- `FileDescriptor` comes from `System` on Apple platforms and from
  `SystemPackage` (swift-system) elsewhere.

Finally, disconnect and close the server's standard input, so that the server
exits:

%include Examples/hello-client/main.swift hello-client-exit

## Running the examples

The package builds both examples. `HelloClient` starts the server binary given
as its first argument, or the `HelloServer` executable in its own directory:

```console
$ swift build --product HelloServer
$ swift build --product HelloClient
$ $(swift build --show-bin-path)/HelloClient $(swift build --show-bin-path)/HelloServer
Tools: greet
Hello, Swift!
```

The client exits with status 0.

## In one process

`InMemoryTransport.makePair()` connects a client and a server in the
same process, without pipes. Tests use it; see [testing.md](testing.md).
`makeGreetServer()` builds the server from above without starting it:

%include Examples/Snippets/QuickStart/QuickStart.swift in-process

## Over HTTP

The SDK's HTTP server transports do not open sockets. Your HTTP server
converts each request to an `HTTPRequest`, passes it to the transport's
`handleRequest(_:)`, and writes the `HTTPResponse` back.

`StatelessHTTPServerTransport` serves 2026-07-28 clients: each request is a
self-contained POST, and one `Server` serves every client:

%include Examples/Snippets/QuickStart/QuickStart.swift http-server

`HTTPClientTransport` connects to a Streamable HTTP endpoint. The client
discovers 2026-07-28 with `server/discover` and falls back to `initialize` for
older servers:

%include Examples/Snippets/QuickStart/QuickStart.swift http-client

Clients that use `initialize` expect a session: route them to a
`StatefulHTTPServerTransport`, one per session. A stateless transport answers
their requests without one; see [rough_edges.md](rough_edges.md#server-api). [protocol.md](protocol.md) describes the
transports and the routing, and
[`Examples/http-server/main.swift`](../Examples/http-server/main.swift) is a
complete server built on SwiftNIO.

## Next steps

- [server.md](server.md): tools, resources, prompts, completion, logging.
- [client.md](client.md): calling servers, and handling sampling, elicitation
  and roots.
- [protocol.md](protocol.md): lifecycle, transports, authorization,
  cancellation and progress.
- [protocol_versions.md](protocol_versions.md): the two protocol eras.
- [testing.md](testing.md): testing servers and clients.
- [troubleshooting.md](troubleshooting.md): logging and common failures.
