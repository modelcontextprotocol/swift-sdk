import MCP

// Snippets for docs/server.md: completion and logging.

// snippet: completion-high-level
func registerHighLevelCompletions(on server: Server) async {
    let languages = ["go", "python", "rust", "swift", "typescript"]
    let files = ["README.md", "Package.swift", "Sources/App/main.swift"]

    await server.addCompletion(for: .prompt(named: "code_review"), argument: "language") { params, _ in
        let prefix = params.argument.value.lowercased()
        let matches = languages.filter { $0.lowercased().hasPrefix(prefix) }
        return Complete.Result(values: matches)
    }

    await server.addCompletion(for: .resource(uri: "file:///project/{path}"), argument: "path") { params, _ in
        let prefix = params.argument.value.lowercased()
        let matches = files.filter { $0.lowercased().hasPrefix(prefix) }
        return Complete.Result(values: matches)
    }
}
// endsnippet

// snippet: completion
func registerCompletions(on server: Server) async {
    let languages = ["go", "python", "rust", "swift", "typescript"]
    let files = ["README.md", "Package.swift", "Sources/App/main.swift"]
    await server.setHandler(for: Complete.self) { params, _ in
        let prefix = params.argument.value.lowercased()
        let candidates: [String]
        switch params.reference {
        case .prompt(let prompt) where prompt.name == "code_review" && params.argument.name == "language":
            candidates = languages
        case .resource(let template) where template.uri == "file:///project/{path}":
            candidates = files
        default:
            candidates = []
        }
        let matches = candidates.filter { $0.lowercased().hasPrefix(prefix) }
        // At most 100 values per result.
        return Complete.Result(
            values: Array(matches.prefix(100)), total: matches.count, hasMore: matches.count > 100)
    }
}
// endsnippet

// snippet: logging-level
/// A server that logs. With the `logging` capability, `log` applies the
/// level the client chose, in either era.
@available(*, deprecated, message: "Uses the deprecated logging API (SEP-2577)")
func makeLoggingServer() async -> Server {
    let server = Server(
        name: "deployer",
        version: "1.0.0",
        capabilities: [.logging, .tools])
    await server.setHandler(for: CallTool.self) { _, context in
        try await context.log(level: .info, logger: "deploy", data: ["message": "starting"])
        try await context.log(level: .error, logger: "deploy", data: ["message": "failed"])
        return []
    }
    return server
}
// endsnippet
