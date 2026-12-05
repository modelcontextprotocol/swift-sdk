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

    return server
}
