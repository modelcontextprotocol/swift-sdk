import Foundation
import MCP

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
