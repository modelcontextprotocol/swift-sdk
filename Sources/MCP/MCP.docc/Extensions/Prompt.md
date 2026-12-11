# ``MCP/Prompt``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

A reusable, user-invocable prompt template exposed by an MCP server.

## Overview

A `Prompt` defines a reusable prompt template that a ``Server`` advertises via ``ListPrompts`` and renders on demand via ``GetPrompt``. Unlike tools (which models invoke), prompts are typically selected by users or host applications to inject structured messages, instructions, and embedded resources into a conversation.

Register prompts on a ``Server`` with ``Server/addPrompt(_:handler:)``—which automatically enables `prompts(listChanged: true)` when `capabilities:` is omitted—and pair them with argument completions via ``Server/addCompletion(for:argument:handler:)``.

> Note: A file that imports both `MCP` and `FoundationModels` sees two types named `Prompt`; write `MCP.Prompt` and `FoundationModels.Prompt`. See <doc:MCP#Name-Collisions>.

### Register Prompts on a Server

``Server/addPrompt(_:handler:)`` automatically validates required arguments (`isRequired == true`) before calling your handler, throwing ``MCPError/invalidParams(_:)`` when any required argument is missing:

```swift
let reviewPrompt = Prompt(
    name: "code_review",
    title: "Code review",
    description: "Builds a structured code review prompt for a language and focus area.",
    arguments: [
        Prompt.Argument(name: "language", description: "Programming language", isRequired: true),
        Prompt.Argument(name: "focus", description: "Area to focus on, such as concurrency or security"),
    ])

await server.addPrompt(reviewPrompt) { arguments, _ in
    let language = arguments["language"] ?? "Swift"
    let focus = arguments["focus"] ?? "correctness"
    return GetPrompt.Result(
        messages: [
            .user("Review this \(language) change with a focus on \(focus)."),
            .assistant("Share the diff and I will review it for \(focus)."),
        ],
        description: "\(language) code review focused on \(focus)")
}

await server.addCompletion(
    for: .prompt(named: "code_review"),
    argument: "language"
) { params, _ in
    let languages = ["Swift", "Python", "TypeScript", "Go", "Rust"]
    let matches = languages.filter { $0.lowercased().hasPrefix(params.argument.value.lowercased()) }
    return Complete.Result(values: matches, total: matches.count, hasMore: false)
}
```

When you install low-level ``ListPrompts`` and ``GetPrompt`` handlers directly with ``Server/setHandler(for:_:)`` (for example, for custom pagination or dynamic catalogs), `isRequired` is not enforced automatically—validate required arguments inside your `GetPrompt` handler and throw ``MCPError/invalidParams(_:)`` when missing.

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
