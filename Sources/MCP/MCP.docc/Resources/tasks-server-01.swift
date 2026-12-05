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

    return server
}
