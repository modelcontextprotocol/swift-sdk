# ``MCP/Sampling``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

Types supporting server-initiated LLM completions through the client.

## Overview

Sampling lets a ``Server`` ask the ``Client`` to run a language-model completion on its behalf (`sampling/createMessage`), optionally with server-provided tools, enabling agentic behaviors while keeping model credentials and user approval on the client.

> Important: Sampling is deprecated by the MCP specification (SEP-2577) and may be removed in the first revision released on or after `2027-07-28`. It remains fully supported on every revision that includes it. To migrate, call the API of an LLM provider directly from the server.

### Handle Sampling on a Client

Declare `[.sampling]` (or `[.sampling(tools: true)]` if you support tool-calling loops) and register a handler before connecting:

```swift
let client = Client(
    name: "my-client",
    version: "1.0.0",
    capabilities: [.sampling])

await client.withSamplingHandler { params in
    // Review the prompt with the user, then invoke your application's model.
    return CreateSamplingMessage.Result(
        model: "my-model",
        stopReason: .endTurn,
        role: .assistant,
        content: .text("Summary of the requested content."))
}
```

- SeeAlso: [MCP Sampling Specification](https://modelcontextprotocol.io/specification/2025-11-25/client/sampling)
- SeeAlso: [MCP Deprecations (2026-07-28)](https://modelcontextprotocol.io/specification/2026-07-28/deprecated)
