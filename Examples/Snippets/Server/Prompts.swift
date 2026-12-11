import Foundation
import MCP

// Snippets for docs/server.md: prompts.

// snippet: prompts-register
let reviewPrompt = Prompt(
    name: "code_review",
    title: "Code review",
    description: "Asks the model to review a change",
    arguments: [
        Prompt.Argument(name: "language", description: "Programming language", isRequired: true),
        Prompt.Argument(name: "focus", description: "What to look at first"),
    ])

func registerPrompts(on server: Server) async {
    await server.setHandler(for: ListPrompts.self) { _, _ in
        [reviewPrompt]
    }
    await server.setHandler(for: GetPrompt.self) { params, _ in
        guard params.name == reviewPrompt.name else {
            throw MCPError.invalidParams("Unknown prompt: \(params.name)")
        }
        // The SDK does not check `isRequired`: validate arguments here.
        guard let language = params.arguments?["language"] else {
            throw MCPError.invalidParams("Missing required argument: language")
        }
        let focus = params.arguments?["focus"] ?? "correctness"
        return GetPrompt.Result(
            messages: [
                .user("Review this \(language) change. Focus on \(focus)."),
                .assistant("Paste the diff and I will review it."),
            ],
            description: "Review of a \(language) change")
    }
}
// endsnippet

// snippet: prompts-content
func reviewMessages(diff: String, screenshot: Data) -> [Prompt.Message] {
    [
        .user(.text("Review the change below.")),
        .user(.resource(.text(diff, uri: "repo://changes/42.diff", mimeType: "text/x-diff"))),
        .user(.image(screenshot, mimeType: "image/png")),
        .user(.resourceLink(Resource(name: "README.md", uri: "repo://files/README.md", mimeType: "text/markdown"))),
    ]
}
// endsnippet

// snippet: prompts-high-level
func registerHighLevelPrompt(on server: Server) async -> Server.PromptRegistration {
    await server.addPrompt(reviewPrompt) { arguments, _ in
        // Required arguments declared on `reviewPrompt` are validated automatically.
        let language = arguments["language"] ?? ""
        let focus = arguments["focus"] ?? "correctness"
        return GetPrompt.Result(
            messages: [
                .user("Review this \(language) change. Focus on \(focus)."),
                .assistant("Paste the diff and I will review it."),
            ],
            description: "Review of a \(language) change")
    }
}
// endsnippet
