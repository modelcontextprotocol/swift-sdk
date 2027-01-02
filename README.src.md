# MCP Swift SDK

[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmodelcontextprotocol%2Fswift-sdk%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/modelcontextprotocol/swift-sdk) [![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmodelcontextprotocol%2Fswift-sdk%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/modelcontextprotocol/swift-sdk)

A Swift SDK for the [Model Context Protocol](https://modelcontextprotocol.io/docs/2026-07-28/getting-started/intro)
(MCP): clients, servers and transports for building tools, prompts and
resources that language-model applications can use.

## Protocol versions

The SDK serves two protocol eras at once:

| Era | Revisions | How a connection starts |
|---|---|---|
| Handshake | 2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05 | `initialize`, then a session |
| Stateless | 2026-07-28 | none: each request carries its version and client capabilities in `_meta`; clients use `server/discover` |

A `Server` serves both by default. A `Client` sends `server/discover` and
connects at 2026-07-28, and falls back to `initialize` for older servers;
`Client.Configuration.handshake` keeps the handshake. See
[docs/protocol_versions.md](docs/protocol_versions.md).

At 2026-07-28 the SDK supports server discovery, SEP-2243 request headers,
`subscriptions/listen` notification streams, multi round-trip requests with
sealed `requestState`, result caching hints, and the tasks extension; tasks
also work at 2025-11-25. Servers serve skills (SEP-2640), and clients load them
verified, at every revision. Servers also serve
[Server Cards](docs/server.md#server-cards) (SEP-2127) and the views of
[MCP Apps](docs/server.md#mcp-apps) (SEP-1865, `io.modelcontextprotocol/ui`);
clients fetch and check the cards, and read the views. The View-Host bridge of
MCP Apps is not implemented. The conformance tier score
is 100% for clients and servers at 2025-11-25 and 2026-07-28; see
[ROADMAP.md](ROADMAP.md).

## Requirements

- Swift 6.2.3 or later (Xcode 26.2 or later).
- macOS 15, iOS 18, Mac Catalyst 18, watchOS 11, tvOS 18, visionOS 2, or Linux
  with glibc or musl. On glibc Linux, default builds link `FoundationNetworking`
  and require `libcurl` (`libcurl.so.4`) at run time (the Static Linux musl SDK
  links `libcurl` statically). Server-only or stdio-only packages can drop this
  dependency by disabling default traits (`traits: []`; see
  [Linux and package traits](docs/quick_start.md#linux-and-package-traits)). For
  older deployment targets (macOS 13 or 14; iOS, Mac Catalyst or tvOS 16 or 17;
  watchOS 9 or 10; visionOS 1), stay on 0.12
  ([platform policy](VERSIONING.md#platforms)).
- The Foundation Models integration ([server](docs/server.md#tools-from-foundation-models),
  [client](docs/client.md#tools-in-a-foundation-models-session)) needs macOS 26, iOS 26,
  visionOS 26 or watchOS 27 at run time, and an SDK with the framework to build.

## Installation

```swift
dependencies: [
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", .upToNextMajor(from: "1.0.0"))
],
targets: [
    .target(name: "MyTarget", dependencies: [.product(name: "MCP", package: "swift-sdk")])
]
```

For server-only or stdio-only packages that do not need `HTTPClientTransport`,
OAuth client flows, or `ServerCard.fetch` (for example, Linux binaries that do
not want a `libcurl` runtime dependency), disable the default `HTTPClient`
package trait (available from 1.1.0; this omits those APIs on Apple platforms as
well — see [docs/quick_start.md](docs/quick_start.md#linux-and-package-traits)):

```swift
.package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.1.0", traits: [])
```

## A server in 30 lines

This server has one tool and runs over stdio
([Examples/hello-server/main.swift](Examples/hello-server/main.swift)):

%include Examples/hello-server/main.swift hello-server

A client calls it the same way in either era:

%include Examples/Snippets/QuickStart/QuickStart.swift in-process

Run the hello examples (`HelloClient` starts `HelloServer` as a subprocess over
stdio and exits it when done):

```bash
swift build --product HelloServer
swift build --product HelloClient
"$(swift build --show-bin-path)/HelloClient"
```

## Documentation

Read the full **[DocC documentation on Swift Package Index](https://swiftpackageindex.com/modelcontextprotocol/swift-sdk/main/documentation/mcp)**
for interactive tutorials, guides, and the complete API reference (or build it
locally with `swift package generate-documentation --target MCP`).

In this repository, the [documentation index](docs/README.md) lists every
feature. Start with:

- [Quick start](docs/quick_start.md): stdio and HTTP servers and clients.
- [Base protocol](docs/protocol.md): lifecycle, transports, notification
  streams, authorization, security, utilities.
- [Server features](docs/server.md): tools, prompts, resources, notifications,
  multi round-trip requests, tasks, skills, Server Cards, MCP Apps, caching,
  logging, handler context.
- [Client features](docs/client.md): tools, roots, sampling, elicitation,
  tasks, skills, Server Cards, MCP Apps, subscriptions, cancellation, errors.
- [Testing](docs/testing.md) and [troubleshooting](docs/troubleshooting.md).
- [Migration guide](docs/migration.md) and [rough edges](docs/rough_edges.md).

## Examples

[`Examples/`](Examples) holds runnable programs and the sources of every
code block in the docs:

| Target | What it shows |
|---|---|
| `HelloServer`, `HelloClient` | A stdio server with one tool, and a client that starts it as a subprocess |
| `HTTPServerExample`, `HTTPClientExample` | One HTTP endpoint for both eras serving a tool, a prompt, and a verified skill, plus its Streamable HTTP client |
| `FoundationModelsExample` | Shared `FoundationModels.Tool` actions run locally in a `LanguageModelSession` and exported over stdio to MCP clients such as OpenCode |
| `MCPAppsExample` | MCP Apps (SEP-1865) server serving an HTML view with CSP metadata, model-visible and app-only tools, and a host client walkthrough |
| `TasksExample` | Long-running MCP tasks with `TaskManager`, progress updates, mid-task elicitation, and `TaskHandle` tracking across both eras |
| `ResourcesExample` | Live resources, URI templates, and `ResourceUpdatedNotification` subscriptions across both protocol eras |
| `*Snippets`, `SnippetTests` | The doc snippets, compiled and tested with the package |

## Repository layout

| Path | Contents |
|---|---|
| `Sources/MCP` | The library |
| `Tests/MCPTests` | Unit and integration tests |
| `docs/` | Guides, generated from `docs/src` by `swift scripts/weave.swift` |
| `design/` | Design notes: the overall design and one note per feature |
| `Examples/` | Runnable examples and doc snippets |
| `conformance/` | Fixtures and baselines for the [MCP conformance suite](https://github.com/modelcontextprotocol/conformance) |
| `interop/` | Interop matrix against the Go and Python SDKs, and its [results](interop/RESULTS.md) |
| `scripts/` | Conformance and interop runners, conformance scorer, docs weaver |

## Project

- [Roadmap](ROADMAP.md)
- [Changelog](CHANGELOG.md)
- [Versioning](VERSIONING.md)
- [Dependency policy](DEPENDENCY_POLICY.md)
- [Contributing](CONTRIBUTING.md)
- [Security](SECURITY.md)

## License

This project is licensed under Apache 2.0 for new contributions, with existing
code under MIT. See [LICENSE](LICENSE).
