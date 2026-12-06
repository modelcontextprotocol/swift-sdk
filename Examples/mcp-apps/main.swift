// MCPAppsExample: an MCP Apps (SEP-1865) weather dashboard server and host
// walkthrough.
//
// Modes:
//
//   # In-process walkthrough (server + app host client):
//   swift run MCPAppsExample
//
//   # Serve over stdio for an MCP Apps host or inspector:
//   swift build --target MCPAppsExample
//   "$(swift build --show-bin-path)/MCPAppsExample" --mcp

import Foundation
import MCP

// MARK: - Server

let dashboardHTML = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <title>Weather Dashboard</title>
      <style>
        body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 16px; }
        .card { border-radius: 12px; padding: 16px; background: #f5f5f7; }
        .temp { font-size: 2rem; font-weight: 600; }
      </style>
    </head>
    <body>
      <main class="card">
        <h1 id="city">Weather</h1>
        <p class="temp" id="temp">--</p>
        <p id="condition">Waiting for tool result…</p>
      </main>
    </body>
    </html>
    """

struct WeatherReading: Sendable {
    var city: String
    var condition: String
    var celsius: Int
}

func currentWeather(for city: String) -> WeatherReading {
    switch city.lowercased() {
    case "paris":
        return WeatherReading(city: "Paris", condition: "partly cloudy", celsius: 19)
    case "tokyo":
        return WeatherReading(city: "Tokyo", condition: "clear", celsius: 24)
    default:
        return WeatherReading(city: city, condition: "sunny", celsius: 21)
    }
}

func makeWeatherAppServer() async throws -> Server {
    let server = Server(
        name: "weather-app-server",
        version: "1.0.0",
        capabilities: [.tools])

    // 1. Register the HTML view at a `ui://` URI with its CSP metadata.
    let dashboard = try UIResource(
        uri: "ui://weather/dashboard.html",
        name: "dashboard",
        html: dashboardHTML,
        title: "Weather Dashboard",
        description: "Displays current conditions and temperature for a city.",
        ui: UIResourceMetadata(
            csp: [.connect(["https://api.weather.example"])],
            prefersBorder: true))
    await server.serveAppResources([dashboard])

    // 2. Attach `UIToolMetadata` to both a model-visible tool and an app-only tool.
    var getWeather = Tool(
        name: "get_weather",
        description: "Returns current weather for a city and displays it in the dashboard view.",
        inputSchema: [
            "type": "object",
            "properties": ["city": ["type": "string", "description": "City name"]],
            "required": ["city"],
        ])
    getWeather.ui = UIToolMetadata(resourceURI: dashboard.uri)

    var refreshDashboard = Tool(
        name: "refresh_dashboard",
        description: "Refreshes the dashboard view without exposing a separate tool to the model.",
        inputSchema: [
            "type": "object",
            "properties": ["city": ["type": "string", "description": "City name"]],
        ])
    refreshDashboard.ui = UIToolMetadata(resourceURI: dashboard.uri, visibility: [.app])

    let tools = [getWeather, refreshDashboard]
    let toolNames = Set(tools.map(\.name))

    await server.setHandler(for: ListTools.self) { _, _ in
        ListTools.Result(tools)
    }
    await server.setHandler(for: CallTool.self) { params, _ in
        guard toolNames.contains(params.name) else {
            throw MCPError.invalidParams("Unknown tool: \(params.name)")
        }
        let city = params.arguments?["city"]?.stringValue ?? "Cupertino"
        let reading = currentWeather(for: city)
        // Text fallback is for hosts without views; structuredContent feeds the view.
        return .structured(
            [
                "city": .string(reading.city),
                "condition": .string(reading.condition),
                "celsius": .int(reading.celsius),
            ],
            content: [.text("\(reading.city): \(reading.condition), \(reading.celsius) °C")])
    }

    return server
}

// MARK: - Host client walkthrough

func runWalkthrough() async throws {
    let server = try await makeWeatherAppServer()
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)

    // Declare UI extension support when constructing the host client.
    let client = Client(name: "weather-app-host", version: "1.0.0", capabilities: [.ui])

    let connection = try await client.connect(transport: clientTransport)
    print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

    let allTools = try await client.listTools().tools
    let modelTools = allTools.filter(\.isVisibleToModel)
    let appOnlyTools = allTools.filter { !$0.isVisibleToModel && $0.isCallableFromApp }
    print("Model-visible tools:", modelTools.map(\.name).joined(separator: ", "))
    print("App-only tools:", appOnlyTools.map(\.name).joined(separator: ", "))

    // Read each tool's UI resource and inspect its effective CSP header.
    // Hosts connecting to untrusted servers should filter server-declared CSP
    // domains before applying `view.contentSecurityPolicy` to the sandboxed frame.
    let listing = try await client.listResources().resources
    if let uri = modelTools.first?.ui?.resourceURI {
        let view = try await client.readAppResource(uri: uri, listing: listing.first { $0.uri == uri })
        print("Loaded view:", view.uri, "(\(view.html.utf8.count) bytes)")
        print("CSP:", view.contentSecurityPolicy)
        print("Prefers border:", view.ui?.prefersBorder ?? false)
    }

    // Call the model-visible tool and inspect both text fallback and structuredContent.
    let weather = try await client.callTool(name: "get_weather", arguments: ["city": "Paris"])
    for text in weather.content.compactMap(\.textValue) {
        print("Text fallback:", text)
    }
    if let structured = weather.structuredContent {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print("Structured content:", String(decoding: try encoder.encode(structured), as: UTF8.self))
    }

    // The view itself can call app-only tools (such as refresh_dashboard).
    let refreshed = try await client.callTool(name: "refresh_dashboard", arguments: ["city": "Tokyo"])
    for text in refreshed.content.compactMap(\.textValue) {
        print("App refresh:", text)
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
        let server = try await makeWeatherAppServer()
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
    #endif
} else {
    try await runWalkthrough()
}
