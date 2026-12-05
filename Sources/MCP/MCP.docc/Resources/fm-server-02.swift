import Foundation
import MCP

#if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    func serveChecklistOverStdio(storeURL: URL) async throws {
        let store = ChecklistStore(fileURL: storeURL)
        let toolset = ChecklistToolset(store: store)
        let server = try await toolset.makeMCPServer()
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
    }
#endif
