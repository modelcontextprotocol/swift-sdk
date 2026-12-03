import Foundation
import Logging
import Testing

@testable import MCP

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@Suite("Roundtrip Tests")
struct RoundtripTests {
    @Test(
        .timeLimit(.minutes(2))
    )
    func testRoundtrip() async throws {
        let (clientToServerRead, clientToServerWrite) = try FileDescriptor.pipe()
        let (serverToClientRead, serverToClientWrite) = try FileDescriptor.pipe()

        var logger = Logger(
            label: "mcp.test.initialize",
            factory: { StreamLogHandler.standardError(label: $0) })
        logger.logLevel = .debug

        let serverTransport = StdioTransport(
            input: clientToServerRead,
            output: serverToClientWrite,
            logger: logger
        )
        let clientTransport = StdioTransport(
            input: serverToClientRead,
            output: clientToServerWrite,
            logger: logger
        )

        let server = Server(
            name: "TestServer",
            version: "1.0.0",
            capabilities: .init(
                prompts: .init(),
                resources: .init(),
                tools: .init()
            )
        )
        await server.setHandler(for: ListTools.self) { _, _ in
            return ListTools.Result(tools: [
                Tool(
                    name: "add",
                    description: "Adds two numbers together",
                    inputSchema: [
                        "a": ["type": "integer", "description": "The first number"],
                        "a": ["type": "integer", "description": "The second number"],
                    ])
            ])
        }
        await server.setHandler(for: CallTool.self) { request, _ in
            guard request.name == "add" else {
                return CallTool.Result(content: [.text(text: "Invalid tool name")], isError: true)
            }

            guard let a = request.arguments?["a"]?.intValue,
                let b = request.arguments?["b"]?.intValue
            else {
                return CallTool.Result(
                    content: [.text(text: "Did not receive valid arguments")], isError: true)
            }

            return CallTool.Result(content: [.text(text: "\(a + b)")])
        }

        // Add resource handlers to server
        await server.setHandler(for: ListResources.self) { _, _ in
            return ListResources.Result(resources: [
                Resource(
                    name: "Example Text",
                    uri: "test://example.txt",
                    description: "A test resource",
                    mimeType: "text/plain"
                ),
                Resource(
                    name: "Test Data",
                    uri: "test://data.json",
                    description: "JSON test data",
                    mimeType: "application/json"
                ),
            ])
        }

        await server.setHandler(for: ReadResource.self) { request, _ in
            guard request.uri == "test://example.txt" else {
                return ReadResource.Result(contents: [.text("Resource not found", uri: request.uri)]
                )
            }
            return ReadResource.Result(contents: [.text("Hello, World!", uri: request.uri)])
        }

        let client = Client(name: "TestClient", version: "1.0", configuration: .handshake)

        try await server.start(transport: serverTransport)

        // The test's time limit is the only one: a step that hangs is cancelled
        // with the test instead of racing a sleep of its own.
        let result = try await client.connect(transport: clientTransport)
        #expect(result.serverInfo?.name == "TestServer")
        #expect(result.serverInfo?.version == "1.0.0")
        #expect(result.capabilities.prompts != nil)
        #expect(result.capabilities.tools != nil)
        #expect(result.protocolVersion == Version.latestHandshake)

        // Ping doesn't return anything, so not throwing is success.
        try await client.ping()

        async let listedTools = client.listTools()
        async let calledTool = client.callTool(name: "add", arguments: ["a": 1, "b": 2])
        let tools = try await listedTools.tools
        #expect(tools.count == 1)
        #expect(tools.first?.name == "add")
        let call = try await calledTool
        #expect(call.isError == false)
        #expect(call.content == [.text(text: "3")])

        async let listedResources = client.listResources()
        async let readResource = client.readResource(uri: "test://example.txt")
        let resources = try await listedResources.resources
        #expect(resources.count == 2)
        #expect(resources.first?.uri == "test://example.txt")
        #expect(resources.first?.name == "Example Text")
        #expect(resources.last?.uri == "test://data.json")
        #expect(resources.last?.name == "Test Data")
        let contents = try await readResource.contents
        #expect(contents == [.text("Hello, World!", uri: "test://example.txt")])

        await server.stop()
        await client.disconnect()
        try? clientToServerRead.close()
        try? clientToServerWrite.close()
        try? serverToClientRead.close()
        try? serverToClientWrite.close()
    }
}
