import Foundation
import MCP

// Snippets for docs/server.md: tools.

// snippet: tools-list
let weatherTool = Tool(
    name: "get_weather",
    description: "Current weather for a city",
    inputSchema: [
        "type": "object",
        "properties": [
            "city": ["type": "string", "description": "City name"],
            "units": ["type": "string", "enum": ["metric", "imperial"]],
        ],
        "required": ["city"],
    ],
    title: "Weather",
    annotations: [.readOnly, .openWorld])

func registerToolList(on server: Server) async {
    await server.setHandler(for: ListTools.self) { _, _ in
        [weatherTool, forecastTool, queryTool]
    }
}
// endsnippet

// snippet: tools-json-schema
/// A tool whose schema names its dialect and reuses a definition. The SDK
/// sends the schema as written and does not resolve `$ref`.
let orderTool = Tool(
    name: "create_order",
    description: "Creates an order",
    inputSchema: [
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "type": "object",
        "properties": [
            "shipping": ["$ref": "#/$defs/address"],
            "billing": ["$ref": "#/$defs/address"],
        ],
        "$defs": [
            "address": [
                "type": "object",
                "properties": ["street": ["type": "string"], "city": ["type": "string"]],
                "required": ["street", "city"],
            ]
        ],
        "required": ["shipping"],
    ])
// endsnippet

// snippet: tools-call
func registerToolCall(on server: Server) async {
    await server.setHandler(for: CallTool.self) { params, _ in
        switch params.name {
        case "get_weather":
            guard let city = params.arguments?["city"]?.stringValue else {
                // A tool failure: the model sees it and can retry.
                return .error("Missing argument: city")
            }
            let units = params.arguments?["units"]?.stringValue ?? "metric"
            return .text("18 degrees (\(units)), clear, in \(city)")
        case "get_forecast":
            return try forecastResult(for: params.arguments?["city"]?.stringValue ?? "Paris")
        default:
            // A protocol error: the client gets a JSON-RPC error, not a result.
            throw MCPError.invalidParams("Unknown tool: \(params.name)")
        }
    }
}
// endsnippet

// snippet: tools-content
func chartResult(png: Data) -> CallTool.Result {
    [
        .text("Temperature over 24 hours"),
        .image(png, mimeType: "image/png"),
        .resource(
            .text("time,celsius\n00:00,12\n", uri: "weather://paris/today.csv", mimeType: "text/csv")),
        .resourceLink(
            Resource(
                name: "week", uri: "weather://paris/week", title: "Weekly forecast",
                mimeType: "application/json")),
    ]
}
// endsnippet

// snippet: tools-structured
struct Forecast: Codable, Sendable {
    let city: String
    let celsius: Double
    let conditions: String
}

let forecastTool = Tool(
    name: "get_forecast",
    description: "Forecast for a city as structured data",
    inputSchema: [
        "type": "object",
        "properties": ["city": ["type": "string"]],
        "required": ["city"],
    ],
    outputSchema: [
        "type": "object",
        "properties": [
            "city": ["type": "string"],
            "celsius": ["type": "number"],
            "conditions": ["type": "string"],
        ],
        "required": ["city", "celsius", "conditions"],
    ])

func forecastResult(for city: String) throws -> CallTool.Result {
    let forecast = Forecast(city: city, celsius: 18, conditions: "clear")
    // Also send the JSON as text, for clients that ignore structuredContent.
    let json = String(decoding: try JSONEncoder().encode(forecast), as: UTF8.self)
    return try .structured(forecast, content: [.text(json)])
}
// endsnippet

// snippet: tools-headers
let queryTool = Tool(
    name: "run_query",
    description: "Runs a read-only query in a region",
    inputSchema: [
        "type": "object",
        "properties": [
            // Mirrored into the Mcp-Param-Region header at 2026-07-28 over HTTP.
            "region": ["type": "string", "x-mcp-header": "Region"],
            "sql": ["type": "string"],
        ],
        "required": ["region", "sql"],
    ])

/// The `Mcp-Param-*` headers of each tool. Call it at startup: a tool with
/// an invalid annotation throws here instead of vanishing from stateless
/// `tools/list` results.
func headerFields(of tools: [Tool]) throws -> [String: [String]] {
    var fields: [String: [String]] = [:]
    for tool in tools {
        fields[tool.name] = try tool.headerParameters().map(\.headerName)
    }
    return fields
}
// endsnippet

// snippet: tools-high-level
struct WeatherQueryArguments: Decodable, Sendable {
    let city: String
    let units: String?
}

func registerHighLevelTools(on server: Server) async -> Server.ToolRegistration {
    await server.addTool(weatherTool, arguments: WeatherQueryArguments.self) { args, _ in
        let units = args.units ?? "metric"
        return .text("18 degrees (\(units)), clear, in \(args.city)")
    }

    return await server.addTool(
        forecastTool,
        arguments: WeatherQueryArguments.self,
        output: Forecast.self
    ) { args, _ in
        Forecast(city: args.city, celsius: 18, conditions: "clear")
    }
}
// endsnippet
