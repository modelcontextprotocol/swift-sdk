// TasksExample: long-running MCP tasks with progress updates and mid-task
// elicitation across both protocol eras (2026-07-28 and 2025-11-25).
//
// Modes:
//
//   # In-process walkthrough (transparent callTool + explicit TaskHandle):
//   swift run TasksExample
//
//   # Serve over stdio for an MCP host or inspector:
//   swift build --target TasksExample
//   "$(swift build --show-bin-path)/TasksExample" --mcp

import Foundation
import MCP

// MARK: - Server

func makeReportServer(tasks: TaskManager) async -> Server {
    let server = Server(
        name: "report-tasks-server",
        version: "1.0.0",
        capabilities: [.tools])

    // Install task handlers before calling `start(transport:)`:
    // `tasks/get` and `tasks/cancel` in both eras, `tasks/result` and `tasks/list`
    // at 2025-11-25, and `tasks/update` (with outcomes inlined in `tasks/get`) at 2026-07-28.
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

            // Ask the user whether to include unpublished drafts when the client can answer
            // form elicitation on this call (as a task in either era, or inline over handshake).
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

// MARK: - Client walkthrough

func runWalkthrough() async throws {
    let tasks = TaskManager(configuration: [
        .defaultTimeToLive(.seconds(600)),
        .pollInterval(.milliseconds(25)),
    ])
    let server = await makeReportServer(tasks: tasks)
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)

    let client = Client(
        name: "report-tasks-client",
        version: "1.0.0",
        capabilities: [.elicitation],
        configuration: [
            .tasks(
                minimumPollInterval: .milliseconds(20),
                augmentation: .whenSupported,
                requestedTimeToLive: .seconds(600))
        ])

    // Answer elicitation questions asked by any running task.
    await client.setElicitationHandler { params, _ in
        switch params {
        case .form(let form):
            print("  [Elicitation prompt] \(form.message)")
            return .accept(["includeDrafts": true])
        case .url(let url):
            print("  [Elicitation URL] \(url.message): \(url.url)")
            return .decline
        case .unknown:
            return .decline
        }
    }

    let connection = try await client.connect(transport: clientTransport)
    print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

    // Listing tools lets the client learn each tool's `execution.taskSupport`.
    let tools = try await client.listTools().tools
    print("Tools:", tools.map(\.name).joined(separator: ", "))

    // 1. Transparent call: `callTool` creates the task, handles elicitation,
    //    polls until completion, and returns the final CallTool.Result.
    print("\n1. Transparent task execution via client.callTool:")
    let transparent = try await client.callTool(name: "generate_report", arguments: ["quarter": "Q3"])
    for text in transparent.content.compactMap(\.textValue) {
        print("  Result:", text)
    }

    // 2. Explicit handle: `submitToolCall` returns `.task(handle)` immediately so
    //    you can inspect its ID/status, cancel it, or await `handle.result()`.
    print("\n2. Explicit task tracking via client.submitToolCall + TaskHandle:")
    switch try await client.submitToolCall(name: "generate_report", arguments: ["quarter": "Q4"]) {
    case .completed(let result):
        for text in result.content.compactMap(\.textValue) {
            print("  Result:", text)
        }
    case .task(let handle):
        let current = try await handle.snapshot()
        print("  Started task \(handle.id) (status: \(current.status.rawValue))")

        let finalResult = try await handle.result()
        for text in finalResult.content.compactMap(\.textValue) {
            print("  Result:", text)
        }

        let completed = try await handle.snapshot()
        print("  Final status:", completed.status.rawValue)
    }

    await client.disconnect()
    await server.stop()
}

// MARK: - Entrypoint

if CommandLine.arguments.contains("--mcp") {
    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        FileHandle.standardError.write(Data("Stdio MCP server mode is not supported on this platform.\n".utf8))
        exit(1)
    #else
        let tasks = TaskManager(configuration: [.defaultTimeToLive(.seconds(600))])
        let server = await makeReportServer(tasks: tasks)
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
    #endif
} else {
    try await runWalkthrough()
}
