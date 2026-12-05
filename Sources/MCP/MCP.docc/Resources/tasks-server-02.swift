import Foundation
import MCP

func makeReportServer(tasks: TaskManager) async -> Server {
    let server = Server(
        name: "report-tasks-server",
        version: "1.0.0",
        capabilities: [.tools])

    await server.serveTasks(with: tasks)

    let generateReport = Tool(
        name: "generate_report",
        description: "Generates a release summary report with progress updates and optional draft inclusion.",
        inputSchema: [
            "type": "object",
            "properties": [
                "quarter": ["type": "string", "description": "Quarter label such as Q4"]
            ],
        ],
        execution: .taskOptional)

    await server.setHandler(for: ListTools.self) { _, _ in
        [generateReport]
    }

    await server.setHandler(for: CallTool.self) { params, context in
        guard params.name == generateReport.name else {
            throw MCPError.invalidParams("Unknown tool: \(params.name)")
        }
        let quarter = params.arguments?["quarter"]?.stringValue ?? "Q4"

        return try await context.runAsTask { task in
            await task.setStatusMessage("Collecting \(quarter) metrics")
            try await task.reportProgress(1, total: 3, message: "Collecting metrics")
            try await Task.sleep(for: .milliseconds(50))

            let canElicit =
                task.handlerContext.clientCapabilities?.elicitation?.form != nil
                && (task.taskID != nil || !task.handlerContext.isStateless)
            var includeDrafts = false
            if canElicit {
                await task.setStatusMessage("Waiting for user confirmation")
                let answer = try await task.requestElicitation(
                    message: "Include unpublished drafts in the \(quarter) report?",
                    requestedSchema: Elicitation.RequestedSchema(
                        properties: ["includeDrafts": ["type": "boolean"]],
                        requiredProperties: ["includeDrafts"]))
                includeDrafts = answer.action == .accept && answer.content?["includeDrafts"]?.boolValue == true
            }

            await task.setStatusMessage("Formatting \(quarter) report")
            try await task.reportProgress(2, total: 3, message: "Formatting report")
            try await Task.sleep(for: .milliseconds(50))
            try await task.reportProgress(3, total: 3, message: "Done")

            let scope = includeDrafts ? "published + draft items" : "published items only"
            return .text("\(quarter) report ready (\(scope)).")
        }
    }

    return server
}
