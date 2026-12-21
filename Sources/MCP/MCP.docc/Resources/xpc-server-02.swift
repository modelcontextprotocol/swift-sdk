import Foundation
import MCP

#if canImport(XPC)
    /// Accepts incoming XPC clients from a listener and runs one independent `Server` per peer.
    func acceptClients(on listener: XPCTransport.Listener) async throws {
        try await withThrowingDiscardingTaskGroup { group in
            for try await serverTransport in try await listener.start() {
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

    #if os(macOS) || targetEnvironment(macCatalyst)
        /// Hosts a `launchd` Mach service that only accepts peers signed by the same Apple team.
        func runMachServiceListener(name: String) async throws {
            let listener = XPCTransport.Listener(
                machServiceName: name,
                peerRequirement: .sameTeam()
            )
            try await acceptClients(on: listener)
        }
    #endif
#endif
