# ``MCP/Elicitation``

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

Types supporting the MCP elicitation flow for collecting structured user input.

## Overview

Elicitation lets an MCP ``Server`` ask the user for structured input (form mode) or out-of-band confirmation at a URL (URL mode) through the client during tool execution. The schema subset mirrors the `2025-11-25` revision of the specification, and elicitation works across both protocol eras:

- At `2025-11-25`, the server sends an `elicitation/create` request (`context.requestElicitation(...)`).
- At `2026-07-28`, the server returns an `input_required` result (``CallTool/Result/inputRequired(_:meta:)``) or asks from inside a running task (`task.requestElicitation(...)`).

### Handle Elicitation on a Client

Declare `[.elicitation]` (form mode) or `[.elicitation(form: true, url: true)]` (both modes) and register a single handler with ``Client/setElicitationHandler(_:)``:

```swift
let client = Client(
    name: "my-client",
    version: "1.0.0",
    capabilities: [.elicitation(form: true, url: true)])

await client.setElicitationHandler { params, _ in
    switch params {
    case .form(let form):
        // Present `form.message` and fields from `form.requestedSchema.properties`.
        return .accept(["confirm": true])
    case .url(let request):
        // Confirm with the user before opening `request.url` out of band.
        return .accept
    case .unknown:
        return .decline
    }
}
```

### Request Elicitation from a Server

Return ``CallTool/Result/inputRequired(_:meta:)`` so the same handler works identically in both stateless (`2026-07-28`) and handshake (`2025-11-25`) eras:

```swift
await server.setHandler(for: CallTool.self) { params, _ in
    if let answer = params.inputResponses?["confirm"]?.elicitation {
        let confirmed = answer.action == .accept && answer.content?["confirm"]?.boolValue == true
        return .text(confirmed ? "Confirmed" : "Cancelled")
    }
    return .inputRequired(
        .requests(
            [
                "confirm": .elicitation(
                    message: "Proceed with deployment?",
                    requestedSchema: Elicitation.RequestedSchema(
                        properties: ["confirm": ["type": "boolean"]],
                        requiredProperties: ["confirm"]))
            ],
            requestState: "build-1234"))
}
```

For mid-task elicitation inside long-running tools, see <doc:LongRunningTasks>.
