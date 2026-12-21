import Foundation
import MCP

// Snippets for docs/protocol.md, section "XPC".

#if canImport(XPC)
    import Darwin

    /// Starts an anonymous XPC listener, connects a client over its endpoint, calls `greet`,
    /// and shuts down cleanly.
    func connectOverAnonymousXPC(
        protocolMode: Client.ProtocolMode = .automatic
    ) async throws -> String {
        // snippet: transport-xpc-anonymous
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
                        let server = Server(name: "xpc-example", version: "1.0.0", capabilities: [.tools])
                        await server.addTool(
                            Tool(
                                name: "greet",
                                description: "Greets a caller over XPC",
                                inputSchema: [
                                    "type": "object",
                                    "properties": ["name": ["type": "string"]],
                                    "required": ["name"],
                                ]
                            )
                        ) { arguments, _ in
                            .text("Hello, \(arguments["name"]?.stringValue ?? "World")!")
                        }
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
        let client = Client(
            name: "xpc-client",
            version: "1.0.0",
            configuration: Client.Configuration(protocolMode: protocolMode)
        )
        let result: CallTool.Result
        do {
            _ = try await client.connect(transport: clientTransport)
            result = try await client.callTool(name: "greet", arguments: ["name": "XPC"])
        } catch {
            await client.disconnect()
            await listener.stop()
            _ = try? await acceptTask.value
            throw error
        }

        await client.disconnect()
        await listener.stop()
        try await acceptTask.value
        // endsnippet
        return result.content.compactMap(\.textValue).joined()
    }

    /// Runs an anonymous XPC server with `PeerIdentity`-based admission control and
    /// `PrincipalResolver` binding, returning the resolved principal reported by the server.
    func connectWithPeerIdentityAdmission(
        protocolMode: Client.ProtocolMode = .automatic
    ) async throws -> String {
        let listener = XPCTransport.Listener()
        let incoming = try await listener.start()
        guard let endpoint = listener.endpoint else {
            await listener.stop()
            throw MCPError.connectionClosed
        }
        let expectedEUID = geteuid()

        let acceptTask = Task {
            try await withThrowingDiscardingTaskGroup { group in
                for try await serverTransport in incoming {
                    group.addTask {
                        let principal = PrincipalResolver { _ in
                            guard let identity = await serverTransport.peerIdentity else { return nil }
                            return "uid:\(identity.effectiveUserIdentifier)"
                        }
                        let server = Server(
                            name: "xpc-admitted",
                            version: "1.0.0",
                            capabilities: [.tools],
                            admissionCheck: { _ in
                                guard let identity = await serverTransport.peerIdentity,
                                    identity.effectiveUserIdentifier == expectedEUID
                                else {
                                    throw MCPError.invalidRequest("Unauthorized XPC caller")
                                }
                            }
                        )
                        await server.addTool(
                            Tool(
                                name: "whoami",
                                description: "Returns the caller's XPC principal",
                                inputSchema: ["type": "object"]
                            )
                        ) { _, context in
                            .text(await principal.principal(for: context) ?? "unknown")
                        }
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

        let client = Client(
            name: "xpc-client",
            version: "1.0.0",
            configuration: Client.Configuration(protocolMode: protocolMode)
        )
        let result: CallTool.Result
        do {
            _ = try await client.connect(transport: XPCTransport(endpoint: endpoint))
            result = try await client.callTool(name: "whoami")
        } catch {
            await client.disconnect()
            await listener.stop()
            _ = try? await acceptTask.value
            throw error
        }

        await client.disconnect()
        await listener.stop()
        try await acceptTask.value
        return result.content.compactMap(\.textValue).joined()
    }

    #if os(macOS) || targetEnvironment(macCatalyst)
        /// Connects a client to a bundled XPC service or LaunchAgent Mach service signed by the
        /// same Apple development team.
        func connectToNamedXPCService(useMachService: Bool = false) async throws -> Client {
            // snippet: transport-xpc-client
            let transport: XPCTransport
            if useMachService {
                transport = XPCTransport(
                    machServiceName: "com.example.mcp.agent",
                    peerRequirement: .sameTeam()
                )
            } else {
                transport = XPCTransport(
                    serviceName: "com.example.app.mcp-tools",
                    peerRequirement: .sameTeam()
                )
            }
            let client = Client(name: "host-app", version: "1.0.0")
            _ = try await client.connect(transport: transport)
            // endsnippet
            return client
        }

        /// Serves a LaunchAgent Mach service with `libxpc`-enforced peer requirements, bounded
        /// concurrent peer servers, and `PeerIdentity`-based admission control and principal
        /// resolution.
        func serveMachService(
            name: String,
            allowedEUID: uid_t,
            maximumConcurrentPeers: Int = 64
        ) async throws {
            // snippet: transport-xpc-listener
            precondition(maximumConcurrentPeers > 0, "maximumConcurrentPeers must be positive")
            actor ActivePeers {
                private let limit: Int
                private var count = 0
                init(limit: Int) { self.limit = limit }
                func tryAcquire() -> Bool {
                    guard count < limit else { return false }
                    count += 1
                    return true
                }
                func release() { count = max(0, count - 1) }
            }
            let listener = XPCTransport.Listener(
                machServiceName: name,
                peerRequirement: .sameTeam()
            )
            // Bound active peer servers on shared Mach services; disconnect excess peers
            // immediately so the accept loop keeps draining.
            let activePeers = ActivePeers(limit: maximumConcurrentPeers)
            try await withThrowingDiscardingTaskGroup { group in
                for try await transport in try await listener.start() {
                    guard await activePeers.tryAcquire() else {
                        await transport.disconnect()
                        continue
                    }
                    group.addTask {
                        let principal = PrincipalResolver { _ in
                            guard let identity = await transport.peerIdentity else { return nil }
                            return "uid:\(identity.effectiveUserIdentifier)"
                        }
                        let server = Server(
                            name: "mach-mcp-server",
                            version: "1.0.0",
                            capabilities: [.tools],
                            admissionCheck: { _ in
                                guard let identity = await transport.peerIdentity,
                                    identity.effectiveUserIdentifier == allowedEUID
                                else {
                                    throw MCPError.invalidRequest("Unauthorized XPC peer")
                                }
                            }
                        )
                        await server.setSubscriptionPrincipal(principal)
                        do {
                            try await server.start(transport: transport)
                            try await withTaskCancellationHandler {
                                try await server.waitUntilFinished()
                            } onCancel: {
                                Task { await server.stop() }
                            }
                        } catch {
                            transport.logger.error("Peer server failed: \(error)")
                        }
                        await server.stop()
                        await activePeers.release()
                    }
                }
            }
            // endsnippet
        }

        /// Entry point for a bundled macOS `.xpc` service using `xpc_main`.
        func runBundledXPCService() -> Never {
            // snippet: transport-xpc-service
            XPCTransport.Listener.runService(peerRequirement: .sameTeam()) { transport in
                let server = Server(name: "bundled-tools", version: "1.0.0", capabilities: [.tools])
                await server.addTool(
                    Tool(
                        name: "ping_tool",
                        description: "Responds with pong",
                        inputSchema: ["type": "object"]
                    )
                ) { _, _ in .text("pong") }
                do {
                    try await server.start(transport: transport)
                    try await server.waitUntilFinished()
                } catch {
                    transport.logger.error("Bundled XPC server failed: \(error)")
                }
                await server.stop()
            }
            // endsnippet
        }
    #endif
#endif
