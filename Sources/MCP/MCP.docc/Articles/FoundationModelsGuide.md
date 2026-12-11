# Integrating with Apple Foundation Models

Share `@Generable` schemas and `FoundationModels.Tool` implementations between an on-device `LanguageModelSession` and MCP servers and clients.

## Overview

On macOS 26, iOS 26, visionOS 26, and watchOS 27 (when `FoundationModels` is available; unavailable on tvOS), `MCP` provides a bidirectional bridge:

1. **Server-side export**: Register existing `FoundationModels.Tool` conformances or `@Generable` argument structs directly on a ``Server`` with `try await server.addTool(...)`—which derives the `tools` capability, generates `inputSchema` and `outputSchema`, and handles `tools/list` and `tools/call`—or build ``MCP/Tool`` definitions manually for custom ``Server/setHandler(for:_:)`` dispatch.
2. **Client-side bridge**: Wrap remote MCP server tools into `Client.LanguageModelTool` values (conforming to `FoundationModels.Tool`) via `Client.listLanguageModelTools(approval:)` so a local `LanguageModelSession` can call them with host approval (`LanguageModelSession` is available on macOS 26, iOS 26, and visionOS 26, and unavailable on watchOS and tvOS).

Because both `MCP` and `FoundationModels` define `Tool` and `Prompt`, qualify them as `MCP.Tool` / `FoundationModels.Tool` and `MCP.Prompt` / `FoundationModels.Prompt` in files that import both modules. See <doc:MCP#Name-Collisions>.

### Export a FoundationModels Tool Over MCP

```swift
#if canImport(FoundationModels) && !os(tvOS)
import FoundationModels
import MCP

@available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
struct UVIndexTool: FoundationModels.Tool {
    let name = "get_uv_index"
    let description = "Today's UV index for a city"

    @Generable
    struct Arguments {
        @Guide(description: "City name")
        var city: String
    }

    func call(arguments: Arguments) async throws -> String {
        "The UV index in \(arguments.city) is 5."
    }
}

@available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
func makeWeatherServer() async throws -> Server {
    let server = Server(name: "weather", version: "1.0.0")
    try await server.addTool(UVIndexTool(), annotations: [.readOnly])
    return server
}
#endif
```

You can also register a `@Generable` argument struct directly with `try await server.addTool(name:description:arguments:handler:)`, or use `try MCP.Tool(tool, annotations: ...)` and `try await tool.call(params)` inside low-level ``Server/setHandler(for:_:)`` handlers when you need custom dispatch or pagination.

### Offer Remote MCP Tools to a LanguageModelSession

> Important: `Tool.Annotations` (such as `readOnlyHint` and `destructiveHint`) are untrusted hints supplied by the server. Do not auto-approve calls based solely on annotations from untrusted servers; apply your own host policy or prompt the user.

```swift
#if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
import FoundationModels
import MCP

@available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
func makeSession(
    with client: Client,
    confirm: @escaping @Sendable (MCP.Tool, [String: Value]) async throws -> Bool
) async throws -> LanguageModelSession {
    let tools = try await client.listLanguageModelTools { tool, arguments in
        // Tool annotations are untrusted server hints; apply host policy or prompt the user.
        try await confirm(tool, arguments)
    }
    return LanguageModelSession(
        tools: tools,
        instructions: "Answer questions using the connected MCP tools.")
}
#endif
```

For a complete step-by-step walkthrough backed by the runnable `FoundationModelsExample` target, see <doc:FoundationModelsIntegration>.
