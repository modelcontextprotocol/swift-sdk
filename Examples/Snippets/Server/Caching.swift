import MCP

// Snippets for docs/server.md: cacheable results (SEP-2549).

// snippet: cache-configuration
func makeCachingServer() -> Server {
    Server(
        info: .init(name: "catalog", version: "1.0.0"),
        capabilities: .init(resources: .init(), tools: .init()),
        configuration: .init(
            cacheHints: [
                ListTools.name: CacheHint(timeToLive: .seconds(60), scope: .public),
                DiscoverServer.name: CacheHint(timeToLive: .seconds(300), scope: .public),
            ],
            defaultCacheHint: CacheHint(timeToLive: .seconds(5), scope: .private)))
}
// endsnippet

// snippet: cache-result
func registerCachedRead(on server: Server) async {
    await server.setHandler(for: ReadResource.self) { params, _ in
        // Hints on the result win over the configuration.
        ReadResource.Result(
            contents: [.text("v1", uri: params.uri)],
            timeToLive: .seconds(1),
            cacheScope: .private)
    }
}
// endsnippet
