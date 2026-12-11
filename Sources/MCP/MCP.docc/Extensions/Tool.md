# ``MCP/Tool``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

An executable capability that an MCP server exposes for language models to invoke.

## Overview

A `Tool` describes an executable capability—such as querying a database, calling an API, or performing a computation—that a ``Server`` advertises through ``ListTools`` and runs in response to ``CallTool``. Each tool specifies:

- A unique ``name``, optional human-readable ``title`` and ``description``, and a JSON Schema ``inputSchema`` (and optional ``outputSchema`` for structured JSON results).
- Optional behavioral hints in ``annotations`` using array-literal descriptors such as `[.readOnly, .openWorld]` or `[.destructive, .closedWorld]`.
- Optional task execution policy in ``execution`` (`.taskForbidden`, `.taskOptional`, or `.taskRequired`).
- Optional MCP Apps UI metadata via ``ui`` (`UIToolMetadata`), linking the tool to a `ui://` view or restricting visibility (`[.app]`).

> Note: A file that imports both `MCP` and `FoundationModels` sees two types named `Tool`; write `MCP.Tool` and `FoundationModels.Tool`. See <doc:MCP#Name-Collisions>.

### Register and Handle Tools on a Server

Register individual tools with ``Server/addTool(_:handler:)`` (raw `[String: Value]` arguments), ``Server/addTool(_:arguments:handler:)`` (strongly typed `Decodable` arguments), or ``Server/addTool(_:arguments:output:handler:)`` (typed arguments plus `Encodable` `structuredContent` with an automatic JSON text fallback).

Distinguish between **protocol errors** (throw an ``MCPError`` such as ``MCPError/invalidParams(_:)`` for unknown tool names or malformed requests) and **tool execution errors** (return ``CallTool/Result`` with `isError: true`, or throw a `LocalizedError` from any `addTool` handler—typed `Decodable` and `Generable` `addTool` overloads also convert argument decoding failures into `isError: true` automatically—so the model can see the failure and retry):

```swift
struct WeatherArguments: Decodable, Sendable {
    var city: String
}

struct WeatherReport: Encodable, Sendable {
    var city: String
    var celsius: Int
}

let weatherTool = Tool(
    name: "get_weather",
    description: "Current weather for a city",
    inputSchema: [
        "type": "object",
        "properties": ["city": ["type": "string", "description": "City name"]],
        "required": ["city"],
    ],
    title: "Weather",
    annotations: [.readOnly, .openWorld],
    outputSchema: [
        "type": "object",
        "properties": ["city": ["type": "string"], "celsius": ["type": "number"]],
        "required": ["city", "celsius"],
    ])

await server.addTool(
    weatherTool,
    arguments: WeatherArguments.self,
    output: WeatherReport.self
) { arguments, _ in
    WeatherReport(city: arguments.city, celsius: 21)
}
```

Use ``Server/addTool(_:arguments:handler:)`` when you want to return custom text alongside `structuredContent` (via `try .structured(report, content: [.text(...)])`) or return `.error(...)` for domain failures. For custom dispatch, pagination, or dynamic tool catalogs, register low-level ``ListTools`` and ``CallTool`` handlers with ``Server/setHandler(for:_:)``.

### Discover and Call Tools from a Client

```swift
let tools = try await client.listTools().tools
let result = try await client.callTool(name: "get_weather", arguments: ["city": "Cork"])

if result.isError {
    print("Tool reported an error:", result.content)
} else if let structured = result.structuredContent {
    print("Structured output:", structured)
}
```

On platforms with Apple Foundation Models, you can also generate `MCP.Tool` definitions directly from `@Generable` types or existing `FoundationModels.Tool` types; see <doc:FoundationModelsGuide> and <doc:FoundationModelsIntegration>.

- SeeAlso: [MCP Tools Specification](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)
