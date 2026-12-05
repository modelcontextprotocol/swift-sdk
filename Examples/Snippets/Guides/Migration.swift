import Foundation
import MCP

// Snippets for docs/migration.md. See scripts/weave.swift.

// snippet: migration-error-switch
/// Describes an error. A `switch` over `MCPError` needs the new cases, or a
/// `default`, and three bindings for `serverError`.
func describeError(_ error: MCPError) -> String {
    switch error {
    case .serverError(let code, let message, let data):
        return "\(code) \(message) \(data.map { "\($0)" } ?? "")"
    case .resourceNotFound(let uri, _):
        return "No resource at \(uri)"
    case .headerMismatch, .missingRequiredClientCapabilities, .unsupportedProtocolVersion:
        return "Protocol error \(error.code): \(error.localizedDescription)"
    default:
        return error.localizedDescription
    }
}
// endsnippet

// snippet: migration-error-data
/// Throws an implementation-defined error with structured `data`.
func throwQuotaExceeded() throws -> Never {
    throw MCPError.serverError(
        code: -32050, message: "Quota exceeded", data: ["retryAfterSeconds": 30])
}
// endsnippet

// snippet: migration-experimental
/// `experimental` takes JSON values; `extensions` is new.
let migratedCapabilities = Client.Capabilities(
    experimental: ["com.example/feature": ["enabled": true, "level": 2]],
    extensions: ["com.example/extension": [:]])
// endsnippet

// snippet: migration-http-response
/// Reads the body of a response.
func responseBody(_ response: HTTPResponse) -> Data? {
    switch response.body {
    case .empty, .stream:
        return nil
    case .data(let data):
        return data
    }
}
// endsnippet

// snippet: migration-handshake-only
/// Keeps the previous behavior: serve `initialize` clients only.
func makeHandshakeOnlyServer() -> Server {
    Server(
        info: .init(name: "legacy", version: "1.0.0"),
        capabilities: .init(tools: .init()),
        configuration: .init(protocolVersions: Version.handshake))
}
// endsnippet

// snippet: migration-handshake-client
/// Keeps the previous behavior: connect with `initialize` only.
func makeHandshakeClient() -> Client {
    Client(
        info: .init(name: "app", version: "1.0.0"),
        configuration: .init(protocolMode: .handshake))
}
// endsnippet

// snippet: migration-oauth-error
/// Reads an authorization failure. A static member matches a code; the details
/// are properties.
func describeAuthorizationError(_ error: any Error) -> String {
    switch error {
    case OAuthAuthorizationError.dpopRequired:
        return "Set OAuthConfiguration.dpop"
    case let error as OAuthAuthorizationError where error.code == .tokenRequestFailed:
        return "Token request failed: \(error.statusCode ?? 0) \(error.oauthError ?? "")"
    default:
        return error.localizedDescription
    }
}
// endsnippet

// snippet: migration-open-struct
/// A `switch` over an open struct needs a `default`.
func describeGrant(_ grantType: OAuthConfiguration.GrantType) -> String {
    switch grantType {
    case .authorizationCode: return "interactive"
    case .clientCredentials, .jwtBearer: return "machine to machine"
    default: return grantType.rawValue
    }
}
// endsnippet

// snippet: migration-client-results
/// The convenience methods return the request's result.
func callAndList(_ client: Client) async throws -> (text: [String], nextCursor: String?) {
    let result = try await client.callTool(name: "echo", arguments: ["text": "hi"])
    let text = result.content.compactMap { block -> String? in
        if case .text(let text, _, _) = block { return text }
        return nil
    }
    let page = try await client.listTools()
    return (text, page.nextCursor)
}
// endsnippet

// snippet: migration-connection-info
/// `connect` returns a `Client.ConnectionInfo`; `serverInfo` is optional.
func describeServer(_ client: Client, transport: any Transport) async throws -> String {
    let connection = try await client.connect(transport: transport)
    let name = connection.serverInfo?.name ?? "unnamed server"
    return "\(name) at \(connection.protocolVersion)"
}
// endsnippet

// snippet: migration-content
/// `annotations` and `meta` default to `nil`.
let greeting: [ContentBlock] = [
    .text("Hello"),
    .image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png"),
]
// endsnippet

// snippet: migration-data-url
/// Reads the bytes of a `data:` URL argument, which is now a `.string`.
func imageBytes(_ arguments: [String: Value]?) -> (mimeType: String, data: Data)? {
    guard let string = arguments?["image"]?.stringValue, let url = DataURL(string) else { return nil }
    return (url.mimeType, url.data)
}

/// Builds a `data:` URL from bytes.
func dataURLString(_ data: Data, mimeType: String) -> String {
    DataURL(data: data, mimeType: mimeType).description
}
// endsnippet

// snippet: migration-http-errors
/// HTTP and OAuth failures are typed errors inside `transportError`.
func describeFailure(_ error: any Error) -> String {
    switch error {
    case MCPError.transportError(let status as HTTPStatusError) where status.isSessionExpired:
        return "The session expired; connect again"
    case MCPError.transportError(let status as HTTPStatusError):
        return "HTTP \(status.statusCode), retry after \(status.value(forHeader: "Retry-After") ?? "?")"
    case MCPError.transportError(let oauth as OAuthAuthorizationError):
        return "Authorization failed: \(oauth.code)"
    default:
        return error.localizedDescription
    }
}
// endsnippet

// snippet: migration-handler-context
/// Registers a tool handler that reports progress through its context.
func registerProgressTool(on server: Server) async {
    await server.setHandler(for: CallTool.self) { params, context in
        try await context.reportProgress(1, total: 2, message: "Working on \(params.name)")
        return .init(content: [.text("Done: \(params.name)")])
    }
}
// endsnippet

// snippet: migration-notification-registration
/// Observes tool list changes while `body` runs, then removes the handler.
func observingToolListChanges(
    on client: Client,
    onChange: @escaping @Sendable () async -> Void,
    during body: () async throws -> Void
) async rethrows {
    let registration = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
        await onChange()
    }
    do {
        try await body()
    } catch {
        await registration.remove()
        throw error
    }
    await registration.remove()
}
// endsnippet

// snippet: migration-request-handle
/// Sends a request; cancelling the calling task cancels the request.
func sendToolCall(_ client: Client, name: String) async throws -> CallTool.Result {
    let request = CallTool.request(.init(name: name))
    return try await client.send(request).value
}

/// Cancels an in-flight request explicitly.
func cancelToolCall(_ handle: RequestHandle<CallTool.Result>) async {
    await handle.cancel(reason: "User cancelled")
}

/// Waits for `handle` without cancelling the request when the waiter is cancelled.
func waitWithoutCancelling<Output: Sendable & Decodable>(
    _ handle: RequestHandle<Output>
) async throws -> Output {
    try await Task { try await handle.value }.value
}
// endsnippet

// snippet: migration-error-code
/// Classifies an error with `MCPError.code`, which is an `MCPError.Code`.
func classifyErrorCode(_ error: MCPError) -> String {
    switch error.code {
    case -32600:
        return "invalid request"
    case -32099 ... -32000:
        return "server error (\(error.code.rawValue))"
    default:
        return "code \(error.code.rawValue)"
    }
}

/// Builds a `serverError` from an integer status code.
func makeCustomServerError(status: Int, message: String) -> MCPError {
    .serverError(code: MCPError.Code(rawValue: status), message: message)
}
// endsnippet

// snippet: migration-capability-flags
/// Capability flags are `Bool` (defaulting to `false`) rather than `Bool?`.
let defaultToolsCapability = Server.Capabilities.Tools()

/// Reads a capability flag through an optional parent capability.
func supportsToolListChanged(_ capabilities: Server.Capabilities) -> Bool {
    capabilities.tools?.listChanged == true
}
// endsnippet

// snippet: migration-content-block
/// Builds consolidated `ContentBlock` values.
func makeContentBlocks(imageData: Data) -> [ContentBlock] {
    [
        .text("Hello"),
        .image(imageData, mimeType: "image/png"),
    ]
}

/// Extracts text from a content block, ignoring other kinds.
func textContent(of block: ContentBlock) -> String? {
    switch block {
    case .text(let text, _, _):
        return text
    case .image, .audio, .resource, .resourceLink, .unknown:
        return nil
    }
}
// endsnippet

// snippet: migration-implementation
/// Creates a server and a client using `Implementation`.
func makeImplementedEndpoints() -> (server: Server, client: Client) {
    let server = Server(
        info: Implementation(
            name: "docs-server",
            version: "1.0.0",
            websiteURL: "https://example.com/server"),
        capabilities: .init(tools: .init()))
    let client = Client(
        info: Implementation(
            name: "docs-client",
            version: "1.0.0",
            websiteURL: "https://example.com/client"))
    return (server, client)
}
// endsnippet

// snippet: migration-admission
/// Gates incoming requests with `admissionCheck` on `Server.init`, replacing `initializeHook`.
func makeRestrictedServer(allowedClientName: String) -> Server {
    Server(
        info: Implementation(name: "restricted", version: "1.0.0"),
        capabilities: .init(tools: .init()),
        admissionCheck: { context in
            guard context.clientInfo?.name == allowedClientName else {
                throw MCPError.invalidRequest("Client not permitted")
            }
        })
}
// endsnippet

// snippet: migration-http-server-response
/// Reads status, headers and body from the `HTTPResponse` struct.
func collectHTTPResponse(_ response: HTTPResponse) async throws -> (
    statusCode: Int, headers: [String: String], payload: Data
) {
    var payload = Data()
    switch response.body {
    case .empty:
        break
    case .data(let data):
        payload = data
    case .stream(let stream):
        for try await chunk in stream {
            payload.append(chunk)
        }
    }
    return (response.statusCode, response.headers, payload)
}
// endsnippet

// snippet: migration-oauth-configuration
/// Builds OAuth configurations using grant-specific factories and `Duration` windows.
func makeOAuthConfigurations(
    redirectURI: URL,
    delegate: any OAuthAuthorizationDelegate
) -> (interactive: OAuthConfiguration, machine: OAuthConfiguration) {
    var interactive = OAuthConfiguration.authorizationCode(
        authentication: .dynamicRegistration,
        redirectURI: redirectURI,
        delegate: delegate)
    interactive.proactiveRefreshWindow = .seconds(60)

    var machine = OAuthConfiguration.clientCredentials(
        authentication: .publicClient(clientID: "my-client"))
    machine.proactiveRefreshWindow = .seconds(90)

    return (interactive, machine)
}
// endsnippet

// snippet: migration-renamed
/// Examples of 0.12.1 APIs renamed to follow the Swift API Design Guidelines.
func runRenamedExamples() async throws -> (value: Value, meta: Metadata, isStrict: Bool) {
    let value = try Value(encoding: ["answer": 42])
    let meta = Metadata(fields: ["vendor.example/trace": .string("abc")])
    let isStrict = Server.Configuration.default.isStrict

    let (clientEnd, serverEnd) = InMemoryTransport.makePair()
    let server = Server(info: Implementation(name: "s", version: "1.0"))
    try await server.start(transport: serverEnd)
    await server.stop()
    try await server.waitUntilFinished()
    await clientEnd.disconnect()

    return (value, meta, isStrict)
}
// endsnippet
