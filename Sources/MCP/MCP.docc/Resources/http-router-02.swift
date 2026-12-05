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
        Task { await reapIdleSessions() }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // 2026-07-28: stateless, handled by one shared Server.
        if request.statelessProtocolVersion != nil {
            return await stateless.handleRequest(request)
        }
        // Handshake era: route existing sessions by Mcp-Session-Id.
        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            guard let session = sessions[id] else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            sessions[id]?.lastUsed = Date()
            sessions[id]?.inFlight += 1
            let response = await session.transport.handleRequest(request)
            if request.method == "DELETE", response.statusCode == 200 {
                await close(id)
                return response
            }
            return tracked(response) { await self.finished(id) }
        }
        // No session: only a POST `initialize` creates one.
        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard sessions.count + pendingSessions < Self.maxSessions else {
            return .error(statusCode: 503, .internalError("Too many sessions"))
        }
        pendingSessions += 1
        defer { pendingSessions -= 1 }
        let transport = StatefulHTTPServerTransport(
            validators: [
                OriginValidator.localhost(port: port),
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ])
        let server = await makeServer(skills: skills)
        do {
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("\(error)"))
        }
        let response = await transport.handleRequest(request)
        if let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body {
            sessions[id] = Session(server: server, transport: transport, inFlight: 1)
            return tracked(response) { await self.finished(id) }
        }
        await server.stop()
        return response
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body, let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        return message["method"] as? String == "initialize"
    }

    private nonisolated func tracked(
        _ response: HTTPResponse, onEnd: @escaping @Sendable () async -> Void
    ) -> HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await onEnd() }
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onEnd()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finished(_ id: String) {
        sessions[id]?.inFlight -= 1
        sessions[id]?.lastUsed = Date()
    }

    private func close(_ id: String) async {
        await sessions.removeValue(forKey: id)?.server.stop()
    }

    private func reapIdleSessions() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                break
            }
            for id in Array(sessions.keys) {
                guard let session = sessions[id], session.inFlight == 0,
                    Date().timeIntervalSince(session.lastUsed) > Self.idleTimeout
                else { continue }
                await close(id)
            }
        }
    }
}
