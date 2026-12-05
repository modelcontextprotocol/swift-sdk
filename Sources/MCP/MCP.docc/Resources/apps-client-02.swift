import Foundation
import MCP

func runWalkthrough() async throws {
    let server = try await makeWeatherAppServer()
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)

    let client = Client(name: "weather-app-host", version: "1.0.0", capabilities: [.ui])

    let connection = try await client.connect(transport: clientTransport)
    print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

    let allTools = try await client.listTools().tools
    let modelTools = allTools.filter(\.isVisibleToModel)
    let appOnlyTools = allTools.filter { !$0.isVisibleToModel && $0.isCallableFromApp }
    print("Model-visible tools:", modelTools.map(\.name).joined(separator: ", "))
    print("App-only tools:", appOnlyTools.map(\.name).joined(separator: ", "))

    // Hosts connecting to untrusted servers should filter server-declared CSP
    // domains before applying `view.contentSecurityPolicy` to the sandboxed frame.
    let listing = try await client.listResources().resources
    if let uri = modelTools.first?.ui?.resourceURI {
        let view = try await client.readAppResource(uri: uri, listing: listing.first { $0.uri == uri })
        print("Loaded view:", view.uri, "(\(view.html.utf8.count) bytes)")
        print("CSP:", view.contentSecurityPolicy)
        print("Prefers border:", view.ui?.prefersBorder ?? false)
    }

    let weather = try await client.callTool(name: "get_weather", arguments: ["city": "Paris"])
    for text in weather.content.compactMap(\.textValue) {
        print("Text fallback:", text)
    }
    if let structured = weather.structuredContent {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print("Structured content:", String(decoding: try encoder.encode(structured), as: UTF8.self))
    }

    let refreshed = try await client.callTool(name: "refresh_dashboard", arguments: ["city": "Tokyo"])
    for text in refreshed.content.compactMap(\.textValue) {
        print("App refresh:", text)
    }

    await client.disconnect()
    await server.stop()
}
