// ResourcesExample: live MCP resources, URI templates, and real-time update
// subscriptions across both protocol eras (2026-07-28 `subscriptions/listen`
// and 2025-11-25 `resources/subscribe`).
//
// Modes:
//
//   # In-process walkthrough (list, template read, subscribe, live update):
//   swift run ResourcesExample
//
//   # Serve over stdio for an MCP host or inspector:
//   swift build --target ResourcesExample
//   "$(swift build --show-bin-path)/ResourcesExample" --mcp

import Foundation
import MCP

// MARK: - Live resource store

actor ConfigStore {
    private var documents: [String: String] = [
        "config://app/settings.json": #"{"theme":"system","refreshSeconds":30}"#,
        "config://env/staging": "LOG_LEVEL=debug\nFEATURE_FLAGS=beta\n",
        "config://env/production": "LOG_LEVEL=warning\nFEATURE_FLAGS=stable\n",
    ]

    func read(_ uri: String) -> String? {
        documents[uri]
    }

    func update(_ uri: String, content: String, notify server: Server) async throws {
        documents[uri] = content
        // Delivers to both 2026-07-28 `subscriptions/listen` streams and
        // 2025-11-25 handshake sessions.
        try await server.notify(ResourceUpdatedNotification.message(uri: uri))
    }
}

// MARK: - Server

func makeResourcesServer(store: ConfigStore) async -> Server {
    let server = Server(
        name: "live-config-server",
        version: "1.0.0",
        capabilities: [.resources(subscribe: true, listChanged: true)])

    await server.setHandler(for: ListResources.self) { _, _ in
        [
            Resource(
                name: "settings",
                uri: "config://app/settings.json",
                title: "Application Settings",
                description: "Live JSON settings for the application.",
                mimeType: "application/json")
        ]
    }

    await server.setHandler(for: ListResourceTemplates.self) { _, _ in
        [
            Resource.Template(
                uriTemplate: "config://env/{name}",
                name: "environment-config",
                description: "Environment variables for a named deployment (staging or production).",
                mimeType: "text/plain")
        ]
    }

    await server.setHandler(for: ReadResource.self) { params, _ in
        guard let text = await store.read(params.uri) else {
            // Standard -32602 error carrying `data.uri` (SEP-2164).
            throw MCPError.resourceNotFound(uri: params.uri)
        }
        let mimeType = params.uri.hasSuffix(".json") ? "application/json" : "text/plain"
        return [.text(text, uri: params.uri, mimeType: mimeType)]
    }

    // Handshake (2025-11-25) subscription handlers; at 2026-07-28 the SDK serves
    // `subscriptions/listen` automatically. Handshake servers can track per-session
    // URIs here when filtering update notifications per client.
    await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
    await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in .init() }

    return server
}

// MARK: - Client walkthrough

actor UpdateInbox {
    private(set) var snapshots: [(uri: String, body: String)] = []

    func record(uri: String, body: String) {
        snapshots.append((uri, body))
    }
}

func runWalkthrough() async throws {
    let store = ConfigStore()
    let server = await makeResourcesServer(store: store)
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)

    let client = Client(name: "live-config-client", version: "1.0.0")
    let inbox = UpdateInbox()

    // Re-read the resource whenever the server announces an update.
    // Capture `client` weakly so the stored notification handler does not retain it.
    await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { [weak client] message in
        guard let client else { return }
        let uri = message.params.uri
        do {
            let contents = try await client.readResource(uri: uri).contents
            guard case .text(let body)? = contents.first?.body else { return }
            print("  [Updated] \(uri) -> \(body)")
            await inbox.record(uri: uri, body: body)
        } catch {
            FileHandle.standardError.write(Data("Failed to refresh \(uri): \(error)\n".utf8))
        }
    }

    let connection = try await client.connect(transport: clientTransport)
    print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

    // 1. Discover concrete resources and URI templates.
    let resources = try await client.listResources().resources
    let templates = try await client.listResourceTemplates().templates
    print("Resources:", resources.map(\.uri).joined(separator: ", "))
    print("Templates:", templates.map(\.uriTemplate).joined(separator: ", "))

    // 2. Read a concrete resource and a URI template expansion.
    let settingsURI = "config://app/settings.json"
    if case .text(let initial)? = try await client.readResource(uri: settingsURI).contents.first?.body {
        print("Initial \(settingsURI):", initial)
    }
    if case .text(let staging)? = try await client.readResource(uri: "config://env/staging").contents.first?.body {
        print("Template config://env/staging:\n\(staging.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    // 3. Subscribe to live updates (uses `subscriptions/listen` at 2026-07-28,
    //    or `resources/subscribe` at 2025-11-25).
    try await client.subscribeToResource(uri: settingsURI)
    print("Subscribed URIs:", await client.subscribedResourceURIs.sorted().joined(separator: ", "))

    // Push a live change from the server and wait for the client to receive it.
    try await store.update(
        settingsURI,
        content: #"{"theme":"dark","refreshSeconds":10}"#,
        notify: server)

    let deadline = ContinuousClock.now + .seconds(3)
    while await inbox.snapshots.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    guard await !inbox.snapshots.isEmpty else {
        throw MCPError.internalError("Timed out waiting for resource update notification for \(settingsURI)")
    }

    try await client.unsubscribeFromResource(uri: settingsURI)
    await client.disconnect()
    await server.stop()
}

// MARK: - Entrypoint

if CommandLine.arguments.contains("--mcp") {
    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        FileHandle.standardError.write(Data("Stdio MCP server mode is not supported on this platform.\n".utf8))
        exit(1)
    #else
        let store = ConfigStore()
        let server = await makeResourcesServer(store: store)
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
    #endif
} else {
    try await runWalkthrough()
}
