import Foundation
import MCP

#if canImport(XPC)
    /// End-to-end anonymous XPC walkthrough that runs on macOS and iOS Simulator without any
    /// `.xpc` bundle or `launchd.plist`.
    func runAnonymousXPCWalkthrough() async throws {
        let listener = XPCTransport.Listener()
        let incoming = try await listener.start()
        guard let endpoint = listener.endpoint else {
            await listener.stop()
            throw MCPError.connectionClosed
        }

        let acceptTask = Task {
            try await withThrowingDiscardingTaskGroup { group in
                for try await serverTransport in incoming {
                    group.addTask {
                        let server = await makeXPCServer(for: serverTransport)
                        do {
                            try await server.start(transport: serverTransport)
                            try await withTaskCancellationHandler {
                                try await server.waitUntilFinished()
                            } onCancel: {
                                Task { await server.stop() }
                            }
                        } catch {
                            serverTransport.logger.error("Peer server failed: \(error)")
                        }
                        await server.stop()
                    }
                }
            }
        }

        let clientTransport = XPCTransport(endpoint: endpoint)
        let client = Client(name: "xpc-example-client", version: "1.0.0")
        do {
            let info = try await client.connect(transport: clientTransport)
            print("Connected to \(info.serverInfo?.name ?? "server") (protocol \(info.protocolVersion))")

            let tools = try await client.listTools().tools
            print("Tools: \(tools.map(\.name).joined(separator: ", "))")

            let greeting = try await client.callTool(name: "greet", arguments: ["name": "XPC"])
            for line in greeting.content.compactMap(\.textValue) {
                print("greet -> \(line)")
            }

            let caller = try await client.callTool(name: "inspect_caller")
            for line in caller.content.compactMap(\.textValue) {
                print("inspect_caller -> \(line)")
            }
        } catch {
            await client.disconnect()
            await listener.stop()
            _ = try? await acceptTask.value
            throw error
        }

        await client.disconnect()
        await listener.stop()
        try await acceptTask.value
        print("Disconnected cleanly.")
    }
#endif
