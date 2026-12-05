# ``MCP/Prompt``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

A reusable, user-invocable prompt template exposed by an MCP server.

## Overview

A `Prompt` defines a reusable prompt template that a ``Server`` advertises via ``ListPrompts`` and renders on demand via ``GetPrompt``. Unlike tools (which models invoke), prompts are typically selected by users or host applications to inject structured messages, instructions, and embedded resources into a conversation.

Declare `capabilities: [.prompts]` (or `[.prompts(listChanged: true)]` if prompts change at runtime) when creating the ``Server``.

> Note: A file that imports both `MCP` and `FoundationModels` sees two types named `Prompt`; write `MCP.Prompt` and `FoundationModels.Prompt`. See <doc:MCP#Name-Collisions>.

### Register Prompts on a Server

The SDK does not automatically enforce `isRequired` on ``Prompt/Argument``; validate required arguments inside your ``GetPrompt`` handler and throw ``MCPError/invalidParams(_:)`` when an argument is missing:

```swift
let reviewPrompt = Prompt(
    name: "code_review",
    title: "Code review",
    description: "Builds a structured code review prompt for a language and focus area.",
    arguments: [
        Prompt.Argument(name: "language", description: "Programming language", isRequired: true),
        Prompt.Argument(name: "focus", description: "Area to focus on, such as concurrency or security"),
    ])

await server.setHandler(for: ListPrompts.self) { _, _ in
    [reviewPrompt]
}

await server.setHandler(for: GetPrompt.self) { params, _ in
    guard params.name == reviewPrompt.name else {
        throw MCPError.invalidParams("Unknown prompt: \(params.name)")
    }
    guard let language = params.arguments?["language"], !language.isEmpty else {
        throw MCPError.invalidParams("Missing required argument: language")
    }
    let focus = params.arguments?["focus"] ?? "correctness"
    return GetPrompt.Result(
        messages: [
            .user("Review this \(language) change with a focus on \(focus)."),
            .assistant("Share the diff and I will review it for \(focus)."),
        ],
        description: "\(language) code review focused on \(focus)")
}
```

### List and Render Prompts from a Client

```swift
let prompts = try await client.listPrompts().prompts
let rendered = try await client.getPrompt(
    name: "code_review",
    arguments: ["language": "Swift", "focus": "concurrency"])

for message in rendered.messages {
    if let text = message.content.textValue {
        print("[\(message.role.rawValue)] \(text)")
    }
}
```

For a complete HTTP server and client example combining tools, prompts, and skills, see <doc:HTTPPromptsAndSkills>.

- SeeAlso: [MCP Prompts Specification](https://modelcontextprotocol.io/specification/2025-11-25/server/prompts)
