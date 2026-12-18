import Foundation
import MCP

#if canImport(XPC) && (os(macOS) || targetEnvironment(macCatalyst))
    /// Connects to a bundled `.xpc` service embedded in the app bundle, verifying in the kernel
    /// that the service is signed by the same Apple development team.
    func connectToBundledXPCService() async throws {
        let transport = XPCTransport(
            serviceName: "com.example.app.mcp-tools",
            peerRequirement: .sameTeam()
        )
        let client = Client(name: "host-app", version: "1.0.0")
        _ = try await client.connect(transport: transport)

        let greeting = try await client.callTool(name: "greet", arguments: ["name": "App Sandbox"])
        for line in greeting.content.compactMap(\.textValue) {
            print(line)
        }
        await client.disconnect()
    }

    /// Connects to a `launchd` Mach service (LaunchAgent or LaunchDaemon) with a same-team
    /// peer requirement.
    func connectToMachService(name: String, isPrivileged: Bool = false) async throws {
        let transport = XPCTransport(
            machServiceName: name,
            isPrivileged: isPrivileged,
            peerRequirement: .sameTeam()
        )
        let client = Client(name: "launch-agent-client", version: "1.0.0")
        _ = try await client.connect(transport: transport)
        _ = try await client.listTools()
        await client.disconnect()
    }
#endif
