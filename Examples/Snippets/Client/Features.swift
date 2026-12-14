import Foundation
import MCP

// Snippets for docs/client.md: roots, sampling and elicitation.

// MARK: - Roots

/// The roots the user opened, kept by the application.
actor Workspace {
    private(set) var roots = [Root(uri: "file:///Users/me/project", name: "project")]

    func add(_ root: Root) { roots.append(root) }
}

/// Exposes the workspace roots to the server.
@available(*, deprecated, message: "Uses the deprecated roots API (SEP-2577)")
func connectWithRoots(transport: any Transport, workspace: Workspace) async throws -> Client {
    // snippet: roots
    let client = Client(
        name: "my-client",
        version: "1.0.0",
        capabilities: [.roots(listChanged: true)])
    await client.withRootsHandler {
        await workspace.roots
    }
    try await client.connect(transport: transport)

    // Later, when the user opens another folder:
    await workspace.add(Root(uri: "file:///Users/me/scratch", name: "scratch"))
    try await client.notifyRootsChanged()  // does nothing at 2026-07-28
    // endsnippet
    return client
}

// MARK: - Sampling

/// A stand-in for the application's model.
func generate(_ prompt: String, system: String?, maxTokens: Int) async throws -> String {
    "Summary of \(prompt.count) characters"
}

/// Answers `sampling/createMessage` with the application's model.
@available(*, deprecated, message: "Uses the deprecated sampling API (SEP-2577)")
func connectWithSampling(transport: any Transport) async throws -> Client {
    // snippet: sampling
    let client = Client(
        name: "my-client",
        version: "1.0.0",
        capabilities: [.sampling])
    await client.withSamplingHandler { params in
        // Show the request to the user here, and let them edit or reject it.
        let prompt = params.messages.flatMap { message in
            message.content.blocks.compactMap(\.textValue)
        }.joined(separator: "\n")
        let completion = try await generate(
            prompt, system: params.systemPrompt, maxTokens: params.maxTokens)
        return CreateSamplingMessage.Result(
            model: "my-model", role: .assistant,
            content: .text(completion), stopReason: .endTurn)
    }
    try await client.connect(transport: transport)
    // endsnippet
    return client
}

// MARK: - Elicitation

/// A stand-in for the application's UI: the user accepts with a name.
func showForm(_ message: String, _ schema: Elicitation.RequestedSchema) async -> [String: Value]? {
    var answers: [String: Value] = [:]
    for (name, property) in schema.properties {
        answers[name] = property.objectValue?["default"] ?? "Ada"
    }
    return answers
}

/// A stand-in for asking the user before opening a URL.
func userAgreesToOpen(_ url: String, _ message: String) async -> Bool { true }

/// Answers `elicitation/create` in both modes.
func connectWithElicitation(transport: any Transport) async throws -> Client {
    // snippet: elicitation
    let client = Client(
        name: "my-client",
        version: "1.0.0",
        capabilities: [.elicitation(form: true, url: true)])
    await client.setElicitationHandler { params, _ in
        switch params {
        case .form(let form):
            // `requestedSchema.properties` holds one flat JSON Schema per field.
            guard let answers = await showForm(form.message, form.requestedSchema) else {
                return .decline
            }
            return .accept(answers)
        case .url(let request):
            // Accepting means the user agreed to open the URL; the result
            // carries no content. Open it outside the handler.
            guard await userAgreesToOpen(request.url, request.message) else {
                return .decline
            }
            return .accept
        case .unknown:
            // A mode from a later revision.
            return .decline
        }
    }
    try await client.connect(transport: transport)
    // endsnippet
    return client
}

// snippet: elicitation-defaults
/// Starting values for a form: each field's `default`, if the server sent one.
func initialAnswers(for schema: Elicitation.RequestedSchema) -> [String: Value] {
    var answers: [String: Value] = [:]
    for (name, field) in schema.properties {
        // A `null` default is not an answer: `content` has no null values.
        if let value = field.objectValue?["default"], !value.isNull {
            answers[name] = value
        }
    }
    return answers
}
// endsnippet

// snippet: elicitation-choices
/// The options of a single-select or multi-select field, with the title to show for each.
func choices(of field: Value) -> [(value: Value, title: String)] {
    guard let raw = field.objectValue else { return [] }
    // A multi-select field lists its options under `items`.
    let schema = (raw["type"]?.stringValue == "array" ? raw["items"]?.objectValue : nil) ?? raw
    if let options = (schema["oneOf"] ?? schema["anyOf"])?.arrayValue {
        // Titled options: [{"const": "#FF0000", "title": "Red"}, ...]
        return options.compactMap { option in
            guard let value = option.objectValue?["const"] else { return nil }
            let title = option.objectValue?["title"]?.stringValue
            return (value: value, title: title ?? value.stringValue ?? "\(value)")
        }
    }
    // Plain options: "enum": ["Red", "Green"]. The deprecated "enumNames" holds the
    // titles by position, so a title that is not a string must not shift the others.
    let values = schema["enum"]?.arrayValue ?? []
    let names = schema["enumNames"]?.arrayValue ?? []
    return values.enumerated().map { index, value in
        let title = index < names.count ? names[index].stringValue : nil
        return (value: value, title: title ?? value.stringValue ?? "\(value)")
    }
}
// endsnippet

/// Handles -32042: the server needs URL elicitations completed first.
func callAfterURLElicitation(_ client: Client) async throws -> [URLElicitationInfo] {
    // snippet: url-elicitation-required
    var pending: [URLElicitationInfo] = []
    await client.addNotificationHandler(for: ElicitationCompleteNotification.self) { message in
        // The server finished the out-of-band flow; retry the request now.
        print("completed: \(message.params.elicitationID)")
    }
    do {
        let content = try await client.callTool(name: "connect-calendar").content
        print(content)
    } catch let error as MCPError where error.code == .urlElicitationRequired {
        print(error.localizedDescription)
        for item in error.data?.objectValue?["elicitations"]?.arrayValue ?? [] {
            guard let fields = item.objectValue,
                fields["mode"]?.stringValue == "url",
                let id = fields["elicitationId"]?.stringValue,
                let url = fields["url"]?.stringValue,
                let message = fields["message"]?.stringValue
            else { continue }
            let elicitation = URLElicitationInfo(elicitationID: id, url: url, message: message)
            // Ask the user, then open elicitation.url in a browser.
            print(elicitation.elicitationID, elicitation.url)
            pending.append(elicitation)
        }
    }
    // endsnippet
    return pending
}
