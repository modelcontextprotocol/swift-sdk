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

struct WeatherArguments: Decodable, Sendable {
    var city: String?
}

struct WeatherReading: Codable, Sendable {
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
    let server = Server(name: "weather-app-server", version: "1.0.0")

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

    let weatherHandler: @Sendable (WeatherArguments, Server.HandlerContext) throws -> CallTool.Result = {
        arguments, _ in
        let reading = currentWeather(for: arguments.city ?? "Cupertino")
        return try .structured(
            reading,
            content: [.text("\(reading.city): \(reading.condition), \(reading.celsius) °C")])
    }
    await server.addTool(getWeather, arguments: WeatherArguments.self, handler: weatherHandler)
    await server.addTool(refreshDashboard, arguments: WeatherArguments.self, handler: weatherHandler)

    return server
}
