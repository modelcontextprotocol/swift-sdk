import Foundation
import MCP

// Snippets for docs/client.md: multi round-trip requests (SEP-2322).

/// Calls a tool whose server asks for a confirmation first.
func deployWithConfirmation(transport: any Transport, mode: Client.ProtocolMode) async throws
    -> (Client, [ContentBlock])
{
    // snippet: mrtr-auto
    let client = Client(
        info: .init(name: "my-client", version: "1.0.0"),
        capabilities: .init(elicitation: .init()),
        configuration: .init(protocolMode: mode, multiRoundTrip: .init(maximumRounds: 5)))

    // This handler answers elicitation/create sent by a 2025-11-25 server and
    // the elicitation input requests of a 2026-07-28 input-required result.
    await client.setElicitationHandler { _, _ in
        .init(action: .accept, content: ["confirm": true])
    }
    try await client.connect(transport: transport)

    // One call, however many rounds the server needs.
    let content = try await client.callTool(name: "deploy", arguments: ["env": "prod"]).content
    // endsnippet
    return (client, content)
}

/// A stand-in for asking the user.
func askUser(_ params: CreateElicitation.Parameters) async -> CreateElicitation.Result {
    .init(action: .accept, content: ["confirm": true])
}

/// A stand-in for the application's model.
func runModel(_ params: CreateSamplingMessage.Parameters) async throws -> CreateSamplingMessage.Result {
    .init(model: "my-model", role: .assistant, content: .text("OK"))
}

/// Answers input-required results without the automatic loop.
func deployManually(transport: any Transport) async throws -> CallTool.Result {
    // snippet: mrtr-manual
    let client = Client(
        info: .init(name: "my-client", version: "1.0.0"),
        capabilities: .init(sampling: .init(), elicitation: .init(), roots: .init()),
        configuration: .init(multiRoundTrip: .init(isEnabled: false)))
    try await client.connect(transport: transport)

    var params = CallTool.Parameters(name: "deploy", arguments: ["env": "prod"])
    var result = try await client.send(CallTool.request(params)).value
    var rounds = 0
    while let requirement = result.inputRequirement {
        rounds += 1
        guard rounds <= 5 else { throw MCPError.internalError("too many rounds") }
        var responses: [String: InputResponse] = [:]
        let requestState: String?
        switch requirement {
        case .requests(let requests, let state):
            requestState = state
            for (key, request) in requests {
                switch request {
                case .elicitation(let params): responses[key] = .elicitation(await askUser(params))
                case .sampling(let params): responses[key] = .sampling(try await runModel(params))
                case .listRoots: responses[key] = .roots(.init(roots: []))
                case .unknown(let method, _): throw MCPError.methodNotFound(method)
                }
            }
        case .requestState(let state):
            // Only requestState: the server is not done yet. Wait before retrying.
            requestState = state
            try await Task.sleep(for: .milliseconds(100))
        }
        // Same name and arguments, the responses, and the state echoed verbatim.
        params = CallTool.Parameters(
            name: params.name, arguments: params.arguments,
            inputResponses: responses.isEmpty ? nil : responses,
            requestState: requestState)
        result = try await client.send(CallTool.request(params)).value
    }
    // endsnippet
    return result
}
