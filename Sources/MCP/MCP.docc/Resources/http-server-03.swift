import Foundation
import MCP

let serverName = "com.example/http-example"
let serverVersion = "1.0.0"

func makeSkillCatalog() throws -> InMemorySkillCatalog {
    let reviewSkill = try SkillPackage(
        path: "swift/code-review",
        files: [
            "SKILL.md": Data(
                """
                ---
                name: code-review
                description: Checklist and conventions for reviewing Swift changes
                ---

                # Swift Code Review

                Before approving a change, read `references/checklist.md` and check every item.
                """.utf8),
            "references/checklist.md": Data(
                """
                # Review Checklist

                - Public API changes preserve source compatibility and include DocC comments.
                - Actors avoid retain cycles by capturing `self` weakly in stored callbacks.
                - New behavior and bug fixes include Swift Testing coverage.
                """.utf8),
        ])
    return InMemorySkillCatalog([reviewSkill])
}

func makeServer(skills: InMemorySkillCatalog) async -> Server {
    let server = Server(name: serverName, version: serverVersion)

    let echo = Tool(
        name: "echo",
        description: "Returns its input",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string", "description": "Text to echo back"]],
            "required": ["text"],
        ])
    await server.addTool(echo) { arguments, _ in
        guard let text = arguments["text"]?.stringValue else {
            throw MCPError.invalidParams("echo needs a string argument \"text\"")
        }
        return .text(text)
    }

    let codeReviewPrompt = Prompt(
        name: "code_review",
        title: "Code review",
        description: "Builds a structured code review prompt for a language and focus area.",
        arguments: [
            Prompt.Argument(name: "language", description: "Programming language of the change", isRequired: true),
            Prompt.Argument(name: "focus", description: "Review focus such as concurrency, security, or API design"),
        ])
    await server.addPrompt(codeReviewPrompt) { arguments, _ in
        guard let language = arguments["language"], !language.isEmpty else {
            throw MCPError.invalidParams("Missing required argument: language")
        }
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

    await server.serveSkills(from: skills)

    return server
}
