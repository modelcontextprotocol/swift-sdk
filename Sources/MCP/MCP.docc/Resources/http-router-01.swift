import Foundation
import MCP

actor Router {
    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed = Date()
        var inFlight = 0
    }

    static let maxSessions = 100
    static let idleTimeout: TimeInterval = 600

    private let port: Int
    private let skills: InMemorySkillCatalog
    private let stateless: StatelessHTTPServerTransport
    private var sessions: [String: Session] = [:]
    private var pendingSessions = 0
    nonisolated let card: ServerCardResponder

    init(port: Int) throws {
        self.port = port
        self.skills = try makeSkillCatalog()
        card = try ServerCardResponder(
            card: ServerCard(
                info: Implementation(name: serverName, version: serverVersion),
                endpoint: URL(string: "http://127.0.0.1:\(port)/mcp")!,
                protocolVersions: Server.Configuration.default.protocolVersions,
                description: "Serves a tool, a prompt, and a verified skill across both protocol eras."),
            endpointPath: "/mcp")
        stateless = StatelessHTTPServerTransport(
            validators: [
                OriginValidator.localhost(port: port),
                AcceptHeaderValidator(mode: .requiresJSON),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
            ])
    }

    func start() async throws {
        try await makeServer(skills: skills).start(transport: stateless)
    }
}
