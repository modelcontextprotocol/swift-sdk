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
                description: "Environment variables for a named deployment.",
                mimeType: "text/plain")
        ]
    }

    await server.setHandler(for: ReadResource.self) { params, _ in
        guard let text = await store.read(params.uri) else {
            throw MCPError.resourceNotFound(uri: params.uri)
        }
        let mimeType = params.uri.hasSuffix(".json") ? "application/json" : "text/plain"
        return [.text(text, uri: params.uri, mimeType: mimeType)]
    }

    // Handshake (2025-11-25) subscription handlers; at 2026-07-28 the SDK serves
    // `subscriptions/listen` automatically. Handshake servers can track per-session
    // URIs here when filtering update notifications per client.
    await server.setHandler(for: SubscribeToResource.self) { _, _ in Empty() }
    await server.setHandler(for: UnsubscribeFromResource.self) { _, _ in Empty() }

    return server
}
