import Foundation
import MCP

#if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    struct ChecklistToolset: Sendable {
        let addTask: AddTaskTool
        let completeTask: CompleteTaskTool
        let listTasks: ListTasksTool

        init(store: ChecklistStore) {
            self.addTask = AddTaskTool(store: store)
            self.completeTask = CompleteTaskTool(store: store)
            self.listTasks = ListTasksTool(store: store)
        }

        /// Tools passed directly to a local FoundationModels `LanguageModelSession`.
        var localTools: [any FoundationModels.Tool] {
            [addTask, completeTask, listTasks]
        }

        /// Runs a prompt locally with Apple's on-device `SystemLanguageModel`.
        func runLocalPrompt(_ prompt: String) async throws {
            let session = LanguageModelSession(
                tools: localTools,
                instructions: """
                    You manage the user's checklist using the provided tools.
                    Always call the tools to add, complete, or inspect tasks rather than guessing.
                    """)
            let response = try await session.respond(to: prompt)
            print(response.content)
        }

        /// Builds an MCP `Server` exporting the exact same tools to external clients.
        func makeMCPServer() async throws -> Server {
            let definitions = [
                try MCP.Tool(
                    addTask,
                    annotations: [.title("Add Task"), .readOnly(false), .nonDestructive, .idempotent(false), .closedWorld]),
                try MCP.Tool(
                    completeTask,
                    annotations: [.title("Complete Task"), .readOnly(false), .nonDestructive, .idempotent, .closedWorld]),
                try MCP.Tool(
                    listTasks,
                    annotations: [.title("List Tasks"), .readOnly, .closedWorld]),
            ]

            let server = Server(
                name: "checklist-foundation-models",
                version: "1.0.0",
                capabilities: [.tools])

            await server.setHandler(for: ListTools.self) { _, _ in
                ListTools.Result(definitions)
            }

            let addTask = self.addTask
            let completeTask = self.completeTask
            let listTasks = self.listTasks
            await server.setHandler(for: CallTool.self) { params, _ in
                switch params.name {
                case addTask.name:
                    return try await addTask.call(params)
                case completeTask.name:
                    return try await completeTask.call(params)
                case listTasks.name:
                    return try await listTasks.call(params)
                default:
                    throw MCPError.invalidParams("Unknown tool: \(params.name)")
                }
            }

            return server
        }
    }
#endif
