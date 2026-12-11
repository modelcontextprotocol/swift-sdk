import Foundation
import MCP

#if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    func runWalkthrough(toolset: ChecklistToolset) async throws {
        // 1. Export the shared tools over an MCP server and connect a client.
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = try await toolset.makeMCPServer()
        try await server.start(transport: serverTransport)

        let client = Client(name: "checklist-client", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)

        // 2. Call tools over MCP and inspect structuredContent.
        _ = try await client.callTool(name: "complete_task", arguments: ["id": 1])
        let report = try await client.callTool(name: "list_tasks", arguments: ["includeCompleted": true])
        if let structured = report.structuredContent {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(structured), as: UTF8.self))
        }

        // 3. Bridge the remote MCP tools back into FoundationModels.Tool values
        //    for a client-side LanguageModelSession, with a host approval gate.
        //    Tool annotations are untrusted server hints, so enforce host policy explicitly.
        let hostAllowedTools: Set<String> = ["list_tasks"]
        let bridgedTools = try await client.listLanguageModelTools { tool, arguments in
            guard hostAllowedTools.contains(tool.name) else {
                // In an interactive host, prompt the user before approving mutating tools.
                print("Denying unapproved tool call \(tool.name)(\(arguments))")
                return false
            }
            return true
        }

        if let remoteList = bridgedTools.first(where: { $0.name == "list_tasks" }) {
            let openOnly = try await remoteList.call(
                arguments: GeneratedContent(json: #"{"includeCompleted": false}"#))
            print("Open tasks via Client.LanguageModelTool: \(openOnly)")
        }

        await client.disconnect()
        await server.stop()
    }
#endif
