import Foundation
import MCP

#if canImport(XPC) && (os(macOS) || targetEnvironment(macCatalyst))
    /// Entry point for a bundled macOS `.xpc` service backed by `xpc_main`.
    ///
    /// Call this once from the service target's `main.swift` (`xpc_main` never returns).
    func startBundledXPCService() -> Never {
        XPCTransport.Listener.runService(peerRequirement: .sameTeam()) { transport in
            let server = await makeXPCServer(for: transport)
            do {
                try await server.start(transport: transport)
                try await server.waitUntilFinished()
            } catch {
                transport.logger.error("Bundled XPC server failed: \(error)")
            }
            await server.stop()
        }
    }
#endif
