// An MCP server over HTTP that serves a tool (`echo`), a prompt (`code_review`),
// and a verified skill (`swift/code-review`) to clients of both protocol eras.
//
//   swift run HTTPServerExample --port 3000
//
// Run the companion client in another terminal:
//
//   swift run HTTPClientExample http://127.0.0.1:3000/mcp
//
// The endpoint is http://127.0.0.1:<port>/mcp. Requests are routed as the SDK
// expects (see docs/protocol.md, "Routing both eras on one endpoint"):
//
// - A request whose MCP-Protocol-Version header names a stateless revision
//   (2026-07-28) goes to one shared Server on a StatelessHTTPServerTransport.
// - Any other request belongs to a handshake session: `initialize` creates a
//   Server and a StatefulHTTPServerTransport, and later requests are routed by
//   their Mcp-Session-Id header. Idle sessions are closed after 10 minutes.
//
// GET /mcp/server-card answers the server's Server Card (SEP-2127), the
// metadata a client can read before it connects.
//
// Limits a deployed server needs too: at most 100 sessions (503 beyond),
// request bodies of at most 4 MiB (413), and the Host and Origin checks of
// OriginValidator for this port. The server has no authentication: anyone who
// can reach the port can use it, so it listens on 127.0.0.1 only.
//
// Try it with curl:
//
//   curl -sN http://127.0.0.1:3000/mcp \
//     -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
//     -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25",
//          "capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'
//
//   curl -s http://127.0.0.1:3000/mcp \
//     -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
//     -H 'MCP-Protocol-Version: 2026-07-28' -H 'Mcp-Method: server/discover' \
//     -d '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{
//          "io.modelcontextprotocol/protocolVersion":"2026-07-28",
//          "io.modelcontextprotocol/clientCapabilities":{}}}}'
//
//   curl -s http://127.0.0.1:3000/mcp/server-card -H 'Accept: application/mcp-server-card+json'

import Foundation
import Logging
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

// MARK: - The MCP server

/// The server's name: in reverse-DNS format, as its Server Card needs.
let serverName = "com.example/http-example"
let serverVersion = "1.0.0"

/// Builds the verified skill catalog once so it can be shared across sessions.
func makeSkillCatalog() throws -> InMemorySkillCatalog {
    let reviewSkill = try SkillPackage(
        path: "swift/code-review",
        files: [
            "SKILL.md": Data(
                """
                ---
                name: code-review
                description: Checklist and conventions for reviewing Swift changes
                ---

                # Swift Code Review

                Before approving a change, read `references/checklist.md` and check every item.
                """.utf8),
            "references/checklist.md": Data(
                """
                # Review Checklist

                - Public API changes preserve source compatibility and include DocC comments.
                - Actors avoid retain cycles by capturing `self` weakly in stored callbacks.
                - New behavior and bug fixes include Swift Testing coverage.
                """.utf8),
        ])
    return InMemorySkillCatalog([reviewSkill])
}

/// A server with a tool (`echo`), a prompt (`code_review`), and a verified skill
/// (`swift/code-review`). The same code serves both protocol eras.
func makeServer(skills: InMemorySkillCatalog) async -> Server {
    let server = Server(
        name: serverName,
        version: serverVersion,
        capabilities: [.tools, .prompts, .resources])

    // MARK: Tools

    let echo = Tool(
        name: "echo",
        description: "Returns its input",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string", "description": "Text to echo back"]],
            "required": ["text"],
        ])
    await server.setHandler(for: ListTools.self) { _, _ in [echo] }
    await server.setHandler(for: CallTool.self) { params, _ in
        guard params.name == echo.name, let text = params.arguments?["text"]?.stringValue else {
            throw MCPError.invalidParams("echo needs a string argument \"text\"")
        }
        return .text(text)
    }

    // MARK: Prompts

    let codeReviewPrompt = Prompt(
        name: "code_review",
        title: "Code review",
        description: "Builds a structured code review prompt for a language and focus area.",
        arguments: [
            Prompt.Argument(name: "language", description: "Programming language of the change", isRequired: true),
            Prompt.Argument(name: "focus", description: "Review focus such as concurrency, security, or API design"),
        ])
    await server.setHandler(for: ListPrompts.self) { _, _ in
        [codeReviewPrompt]
    }
    await server.setHandler(for: GetPrompt.self) { params, _ in
        guard params.name == codeReviewPrompt.name else {
            throw MCPError.invalidParams("Unknown prompt: \(params.name)")
        }
        guard let language = params.arguments?["language"], !language.isEmpty else {
            throw MCPError.invalidParams("Missing required argument: language")
        }
        let focus = params.arguments?["focus"] ?? "correctness"
        return GetPrompt.Result(
            messages: [
                .user("Review this \(language) change with a focus on \(focus)."),
                .assistant("Share the diff and I will review it for \(focus)."),
            ],
            description: "\(language) code review focused on \(focus)")
    }

    // MARK: Skills

    await server.serveSkills(from: skills)

    return server
}

// MARK: - Routing

actor Router {
    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed = Date()
        /// Requests whose response, or SSE stream, has not ended.
        var inFlight = 0
    }

    static let maxSessions = 100
    static let idleTimeout: TimeInterval = 600

    private let port: Int
    private let skills: InMemorySkillCatalog
    private let stateless: StatelessHTTPServerTransport
    private var sessions: [String: Session] = [:]
    /// `initialize` requests whose session is not stored yet: they count
    /// toward the limit, since the actor runs other requests at each await.
    private var pendingSessions = 0
    /// Answers GET /mcp/server-card.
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

    /// Starts the shared stateless server and the idle-session reaper.
    func start() async throws {
        try await makeServer(skills: skills).start(transport: stateless)
        Task { await reapIdleSessions() }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // 2026-07-28: no session, one shared server.
        if request.statelessProtocolVersion != nil {
            return await stateless.handleRequest(request)
        }
        // Handshake era: route by session.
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
        // A refused `initialize` (an initialize hook threw) is a stream with
        // the header too: the transport refuses later requests with its ID,
        // and the reaper closes the session once its stream has ended.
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

    /// Calls `onEnd` when the response, or its SSE stream, ends.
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

    /// Closes sessions with nothing in flight and no request for 10 minutes.
    private func reapIdleSessions() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                break
            }
            for id in Array(sessions.keys) {
                // Read the live entry: a request may have arrived during an await.
                guard let session = sessions[id], session.inFlight == 0,
                    Date().timeIntervalSince(session.lastUsed) > Self.idleTimeout
                else { continue }
                await close(id)
            }
        }
    }
}

// MARK: - SwiftNIO adapter

/// Converts NIO requests to `HTTPRequest`, and `HTTPResponse` back, including SSE streams.
final class HTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// The largest request body accepted.
    static let maxBodySize = 4 << 20

    private let router: Router
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var bodyTooLarge = false
    private var task: Task<Void, Never>?

    init(router: Router) { self.router = router }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            body.clear()
            bodyTooLarge = false
        case .body(var chunk):
            guard !bodyTooLarge else { return }
            guard body.readableBytes + chunk.readableBytes <= Self.maxBodySize else {
                bodyTooLarge = true
                body.clear()
                return
            }
            body.writeBuffer(&chunk)
        case .end:
            guard let head else { return }
            if bodyTooLarge {
                let response = HTTPResponse.error(statusCode: 413, .invalidRequest("Request body too large"))
                nonisolated(unsafe) let context = context
                task = Task {
                    await self.write(response, version: head.version, context: context)
                    context.eventLoop.execute { context.close(promise: nil) }
                }
                return
            }
            let request = makeRequest(head)
            nonisolated(unsafe) let context = context
            task = Task {
                let response: HTTPResponse
                if request.path == "/mcp" {
                    response = await router.handle(request)
                } else if let card = router.card.response(to: request) {
                    response = card
                } else {
                    response = .error(statusCode: 404, .invalidRequest("Not Found"))
                }
                await self.write(response, version: head.version, context: context)
            }
        }
    }

    /// The client went away: cancel the response, which ends its SSE stream.
    func channelInactive(context: ChannelHandlerContext) {
        task?.cancel()
        context.fireChannelInactive()
    }

    private func makeRequest(_ head: HTTPRequestHead) -> HTTPRequest {
        let bytes = body.readableBytes > 0 ? body.getBytes(at: body.readerIndex, length: body.readableBytes) : nil
        let path = String(head.uri.split(separator: "?").first ?? "")
        // The field lines as received, so the transport can refuse a repeated MCP header.
        return HTTPRequest(
            method: head.method.rawValue, headerFields: Array(head.headers), body: bytes.map { Data($0) },
            path: path)
    }

    private func write(_ response: HTTPResponse, version: HTTPVersion, context: ChannelHandlerContext) async {
        nonisolated(unsafe) let context = context
        let responseHead = HTTPResponseHead(
            version: version, status: HTTPResponseStatus(statusCode: response.statusCode),
            headers: HTTPHeaders(response.headers.map { ($0.key, $0.value) }))

        // Each write completes before the next event is read, so a slow
        // client slows the stream down instead of filling NIO's buffers.
        let send: @Sendable (HTTPServerResponsePart) async throws -> Void = { part in
            try await context.eventLoop.flatSubmit {
                context.writeAndFlush(self.wrapOutboundOut(part))
            }.get()
        }
        do {
            try await send(.head(responseHead))
            switch response.body {
            case .empty:
                break
            case .data(let data):
                try await send(.body(.byteBuffer(ByteBuffer(bytes: data))))
            case .stream(let events):
                for try await chunk in events { try await send(.body(.byteBuffer(ByteBuffer(bytes: chunk)))) }
            }
        } catch {}  // the stream or a write failed: end the response
        context.eventLoop.execute {
            context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}

// MARK: - Main

var port = 3000
if let index = CommandLine.arguments.firstIndex(of: "--port"), index + 1 < CommandLine.arguments.count {
    port = Int(CommandLine.arguments[index + 1]) ?? port
}

let router = try Router(port: port)
try await router.start()

let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
let bootstrap = ServerBootstrap(group: group)
    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer { channel in
        channel.pipeline.configureHTTPServerPipeline().flatMap {
            channel.pipeline.addHandler(HTTPHandler(router: router))
        }
    }
let channel = try await bootstrap.bind(host: "127.0.0.1", port: port).get()
print("MCP server listening on http://127.0.0.1:\(port)/mcp")
try await channel.closeFuture.get()
