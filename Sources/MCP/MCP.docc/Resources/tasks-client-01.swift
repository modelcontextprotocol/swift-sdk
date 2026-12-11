import Foundation
import MCP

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

    let tools = try await client.listTools().tools
    print("Tools:", tools.map(\.name).joined(separator: ", "))

    print("\n1. Transparent task execution via client.callTool:")
    let transparent = try await client.callTool(name: "generate_report", arguments: ["quarter": "Q3"])
    for text in transparent.content.compactMap(\.textValue) {
        print("  Result:", text)
    }
}
