// XPCExample: native Apple XPC (`xpc_connection_t`) MCP server and client walkthrough.
//
// Modes:
//
//   # Self-contained end-to-end walkthrough over an anonymous XPC listener:
//   swift run XPCExample
//
//   # Host a LaunchAgent Mach service (macOS & Mac Catalyst; must be code-signed
//   # with an Apple Developer Team certificate so `.sameTeam()` accepts peers—
//   # see Examples/xpc/README.md for `codesign` and `launchd.plist` setup):
//   /path/to/signed/XPCExample --mach-server com.example.mcp.xpc
//
//   # Connect a client signed by the same team to that Mach service:
//   /path/to/signed/XPCExample --mach-client com.example.mcp.xpc

import Foundation
import MCP

#if canImport(XPC)
    import Darwin

    /// Builds one MCP `Server` instance bound to an accepted `XPCTransport`.
    ///
    /// Uses the transport's kernel-verified `peerIdentity` both to admit only same-user callers
    /// and to expose caller credentials in the `inspect_caller` tool.
    private func makeXPCServer(for transport: XPCTransport, allowedEUID: uid_t = geteuid()) async -> Server {
        let principalResolver = PrincipalResolver { _ in
            guard let identity = await transport.peerIdentity else { return nil }
            return "uid:\(identity.effectiveUserIdentifier)"
        }

        let server = Server(
            name: "xpc-example-server",
            version: "1.0.0",
            capabilities: [.tools],
            admissionCheck: { _ in
                guard let identity = await transport.peerIdentity else {
                    throw MCPError.invalidRequest("Missing XPC peer identity")
                }
                guard identity.effectiveUserIdentifier == allowedEUID else {
                    throw MCPError.invalidRequest("Caller EUID \(identity.effectiveUserIdentifier) is not authorized")
                }
            }
        )

        await server.addTool(
            Tool(
                name: "greet",
                description: "Greets a caller over XPC",
                inputSchema: [
                    "type": "object",
                    "properties": ["name": ["type": "string"]],
                    "required": ["name"],
                ],
                annotations: [.readOnly]
            )
        ) { arguments, _ in
            let name = arguments["name"]?.stringValue ?? "World"
            return .text("Hello, \(name)!")
        }

        await server.addTool(
            Tool(
                name: "inspect_caller",
                description: "Reports the kernel-verified XPC peer identity of the connected client",
                inputSchema: ["type": "object"],
                annotations: [.readOnly]
            )
        ) { _, context in
            guard let identity = await transport.peerIdentity else {
                return .error("Peer identity unavailable")
            }
            let principal = await principalResolver.principal(for: context) ?? "unknown"
            let pidText = identity.processIdentifier.map(String.init) ?? "unavailable"
            return .text(
                "pid=\(pidText) euid=\(identity.effectiveUserIdentifier) egid=\(identity.effectiveGroupIdentifier) principal=\(principal)"
            )
        }

        return server
    }

    private func servePeer(_ transport: XPCTransport) async {
        let server = await makeXPCServer(for: transport)
        do {
            try await server.start(transport: transport)
            try await withTaskCancellationHandler {
                try await server.waitUntilFinished()
            } onCancel: {
                Task { await server.stop() }
            }
        } catch {
            FileHandle.standardError.write(Data("Peer server ended with error: \(error)\n".utf8))
        }
        await server.stop()
    }

    private func runAnonymousWalkthrough() async throws {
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
                        await servePeer(serverTransport)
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

    #if os(macOS) || targetEnvironment(macCatalyst)
        private actor ActivePeerCounter {
            private var count = 0
            private let limit: Int

            init(limit: Int) {
                self.limit = limit
            }

            func tryAcquire() -> Bool {
                guard count < limit else { return false }
                count += 1
                return true
            }

            func release() {
                count = max(0, count - 1)
            }
        }

        private func runMachServer(name: String, maximumConcurrentPeers: Int = 64) async throws {
            let listener = XPCTransport.Listener(
                machServiceName: name,
                peerRequirement: .sameTeam()
            )
            let incoming = try await listener.start()
            print(
                "Listening on Mach service \(name) (same-team peer requirement, max \(maximumConcurrentPeers) concurrent peers)..."
            )

            let activePeers = ActivePeerCounter(limit: maximumConcurrentPeers)
            try await withThrowingDiscardingTaskGroup { group in
                for try await serverTransport in incoming {
                    guard await activePeers.tryAcquire() else {
                        await serverTransport.disconnect()
                        continue
                    }
                    group.addTask {
                        await servePeer(serverTransport)
                        await activePeers.release()
                    }
                }
            }
        }

        private func runMachClient(name: String) async throws {
            let transport = XPCTransport(
                machServiceName: name,
                peerRequirement: .sameTeam()
            )
            let client = Client(name: "xpc-mach-client", version: "1.0.0")
            do {
                let info = try await client.connect(transport: transport)
                print("Connected to Mach service \(name) (\(info.serverInfo?.name ?? "server"))")

                let greeting = try await client.callTool(name: "greet", arguments: ["name": "LaunchAgent"])
                for line in greeting.content.compactMap(\.textValue) {
                    print("greet -> \(line)")
                }

                let caller = try await client.callTool(name: "inspect_caller")
                for line in caller.content.compactMap(\.textValue) {
                    print("inspect_caller -> \(line)")
                }
            } catch {
                await client.disconnect()
                throw error
            }

            await client.disconnect()
        }
    #endif

    private func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty {
            try await runAnonymousWalkthrough()
            return
        }

        #if os(macOS) || targetEnvironment(macCatalyst)
            if args.count == 2, !args[1].isEmpty, !args[1].utf8.contains(0) {
                if args[0] == "--mach-server" {
                    try await runMachServer(name: args[1])
                    return
                }
                if args[0] == "--mach-client" {
                    try await runMachClient(name: args[1])
                    return
                }
            }
        #endif

        FileHandle.standardError.write(
            Data("Usage: XPCExample [--mach-server <name> | --mach-client <name>]\n".utf8)
        )
        exit(2)
    }

    do {
        try await main()
    } catch {
        FileHandle.standardError.write(Data("XPCExample error: \(error)\n".utf8))
        exit(1)
    }
#else
    FileHandle.standardError.write(
        Data("XPCExample requires Apple's XPC framework.\n".utf8)
    )
    exit(1)
#endif
