import Foundation
import MCP

#if canImport(XPC)
    import Darwin

    /// Creates a per-connection MCP `Server` whose admission check verifies the remote XPC peer's
    /// effective user identifier and whose `inspect_caller` tool reports its kernel-verified identity.
    func makeXPCServer(for transport: XPCTransport, allowedEUID: uid_t = geteuid()) async -> Server {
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
                    throw MCPError.invalidRequest("Unauthorized XPC caller")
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
#endif
