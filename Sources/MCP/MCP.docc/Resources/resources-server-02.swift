import Foundation
import MCP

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
        try await server.notify(ResourceUpdatedNotification.message(uri: uri))
    }
}

func makeResourcesServer(store: ConfigStore) async throws -> Server {
    let server = Server(name: "live-config-server", version: "1.0.0")

    let settingsURI = "config://app/settings.json"
    await server.addResource(
        Resource(
            name: "settings",
            uri: settingsURI,
            title: "Application Settings",
            description: "Live JSON settings for the application.",
            mimeType: "application/json")
    ) { _ in
        guard let text = await store.read(settingsURI) else {
            throw MCPError.resourceNotFound(uri: settingsURI)
        }
        return [.text(text, uri: settingsURI, mimeType: "application/json")]
    }

    try await server.addResourceTemplate(
        Resource.Template(
            uriTemplate: "config://env/{name}",
            name: "environment-config",
            description: "Environment variables for a named deployment (staging or production).",
            mimeType: "text/plain")
    ) { uri, variables, _ in
        guard let name = variables["name"], let text = await store.read("config://env/\(name)") else {
            throw MCPError.resourceNotFound(uri: uri)
        }
        return [.text(text, uri: uri, mimeType: "text/plain")]
    }

    // Handshake (2025-11-25) subscription handlers; registering them derives
    // `resources.subscribe = true` while preserving `listChanged: true`. At
    // 2026-07-28 the SDK serves `subscriptions/listen` automatically.
    await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
    await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in .init() }

    return server
}
