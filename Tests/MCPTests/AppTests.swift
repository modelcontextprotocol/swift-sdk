import Foundation
import Testing

@testable import MCP

// MCP Apps (SEP-1865): the wire types against the specification's examples
// (ext-apps v2.0.4, specification/draft/apps.mdx), the CSP builder, serving
// views, and reading them as a host.

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(json.utf8))
}

private func encoded(_ value: some Encodable) throws -> Value {
    try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
}

private func statelessMessage(id: Int, method: String, params: [String: Value] = [:]) -> String {
    var params = params
    params["_meta"] = [
        MetaKey.protocolVersion: .string(Version.v2026_07_28), MetaKey.clientCapabilities: [:],
    ]
    let value: Value = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)]
    return String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
}

private let dashboardURI = "ui://weather-server/dashboard-template"

private let weatherMeta = UIResourceMetadata(
    csp: .init(connectDomains: ["https://api.openweathermap.org"], resourceDomains: ["https://cdn.jsdelivr.net"]),
    prefersBorder: true)

@Suite("MCP Apps wire types")
struct AppWireTests {
    @Test("A tool for the model and the view (Resource Discovery example)")
    func toolForBoth() throws {
        let json = """
            {"name": "get_weather", "description": "Get current weather for a location",
             "inputSchema": {"type": "object", "properties": {"location": {"type": "string"}}},
             "_meta": {"ui": {"resourceUri": "\(dashboardURI)", "visibility": ["model", "app"]}}}
            """
        let tool = try decode(Tool.self, json)
        #expect(tool.ui == UIToolMetadata(resourceURI: dashboardURI, visibility: [.model, .app]))
        #expect(tool.isVisibleToModel)
        #expect(tool.isCallableFromApp)
        #expect(try encoded(tool) == decode(Value.self, json))
    }

    @Test("An app-only tool is hidden from the model (Resource Discovery example)")
    func appOnlyTool() throws {
        let tool = try decode(
            Tool.self,
            """
            {"name": "refresh_dashboard", "description": "Refresh dashboard data", "inputSchema": {"type": "object"},
             "_meta": {"ui": {"resourceUri": "\(dashboardURI)", "visibility": ["app"]}}}
            """)
        #expect(!tool.isVisibleToModel)
        #expect(tool.isCallableFromApp)
    }

    @Test("Visibility: omitted means both, a model-only tool, an empty list, an unknown value")
    func visibility() {
        var tool = Tool(name: "t", description: nil, inputSchema: ["type": "object"])
        #expect(tool.ui == nil && tool.isVisibleToModel && tool.isCallableFromApp)
        tool.ui = UIToolMetadata(resourceURI: dashboardURI)
        #expect(tool.isVisibleToModel && tool.isCallableFromApp)
        tool.ui = UIToolMetadata(visibility: [.model])
        #expect(tool.isVisibleToModel && !tool.isCallableFromApp)
        tool.ui = UIToolMetadata(visibility: [])
        #expect(!tool.isVisibleToModel && !tool.isCallableFromApp)
        tool.ui = UIToolMetadata(visibility: ["agent"])
        #expect(tool.ui?.visibility == ["agent"])
        #expect(!tool.isVisibleToModel && !tool.isCallableFromApp)
    }

    @Test("The deprecated flat key is read, never written, and the setter removes it")
    func legacyResourceUri() throws {
        var tool = try decode(
            Tool.self,
            #"{"name": "t", "inputSchema": {"type": "object"}, "_meta": {"ui/resourceUri": "ui://old", "x": 1}}"#)
        #expect(tool.ui == UIToolMetadata(resourceURI: "ui://old"))

        let both = try decode(
            Tool.self,
            #"{"name": "t", "inputSchema": {"type": "object"}, "_meta": {"ui/resourceUri": "ui://old", "ui": {"resourceUri": "ui://new", "visibility": ["app"]}}}"#
        )
        #expect(both.ui == UIToolMetadata(resourceURI: "ui://new", visibility: [.app]))

        let visibilityOnly = try decode(
            Tool.self,
            #"{"name": "t", "inputSchema": {"type": "object"}, "_meta": {"ui/resourceUri": "ui://old", "ui": {"visibility": ["app"]}}}"#
        )
        #expect(visibilityOnly.ui == UIToolMetadata(resourceURI: "ui://old", visibility: [.app]))

        tool.ui = UIToolMetadata(resourceURI: "ui://new")
        #expect(tool.meta?.fields == ["ui": ["resourceUri": "ui://new"], "x": 1])
    }

    @Test("Setters keep unknown keys of _meta and of _meta.ui; nil removes _meta.ui")
    func settersKeepUnknownKeys() throws {
        var tool = try decode(
            Tool.self,
            #"{"name": "t", "inputSchema": {"type": "object"}, "_meta": {"other": true, "ui": {"future": 1, "visibility": ["app"]}}}"#
        )
        tool.ui = UIToolMetadata(resourceURI: "ui://v")
        #expect(tool.meta?.fields == ["other": true, "ui": ["future": 1, "resourceUri": "ui://v"]])
        tool.ui = nil
        #expect(tool.meta?.fields == ["other": true])

        var resource = Resource(name: "r", uri: "ui://v")
        resource.ui = UIResourceMetadata(prefersBorder: false)
        #expect(resource.meta?.fields == ["ui": ["prefersBorder": false]])
        resource.ui = nil
        #expect(resource.meta == nil)
    }

    @Test("Resource metadata on the listing and on the content item (Metadata Location example)")
    func resourceMeta() throws {
        let listing = try decode(
            Resource.self,
            """
            {"uri": "\(dashboardURI)", "name": "weather_dashboard", "description": "Interactive weather dashboard view",
             "mimeType": "text/html;profile=mcp-app",
             "_meta": {"ui": {"csp": {"connectDomains": ["https://api.openweathermap.org"],
                                      "resourceDomains": ["https://cdn.jsdelivr.net"]}, "prefersBorder": true}}}
            """)
        #expect(listing.ui == weatherMeta)
        let content = try decode(
            Resource.Content.self,
            """
            {"uri": "\(dashboardURI)", "mimeType": "text/html;profile=mcp-app", "text": "<!DOCTYPE html><html>...</html>",
             "_meta": {"ui": {"csp": {"connectDomains": ["https://api.openweathermap.org"],
                                      "resourceDomains": ["https://cdn.jsdelivr.net"]}, "prefersBorder": true}}}
            """)
        #expect(content.ui == weatherMeta)
    }

    @Test("Permissions are presence flags; domain is kept as is")
    func permissions() throws {
        let meta = try decode(
            UIResourceMetadata.self,
            #"{"permissions": {"camera": {}, "clipboardWrite": true, "microphone": null, "geolocation": false}, "domain": "a904794854a047f6.claudemcpcontent.com"}"#
        )
        #expect(meta.permissions == .init(camera: true, clipboardWrite: true))
        #expect(meta.permissions?.policyFeatures == ["camera", "clipboard-write"])
        #expect(meta.domain == "a904794854a047f6.claudemcpcontent.com")
        #expect(
            try encoded(meta)
                == decode(
                    Value.self,
                    #"{"permissions": {"camera": {}, "clipboardWrite": {}}, "domain": "a904794854a047f6.claudemcpcontent.com"}"#
                ))
    }

    @Test("Decoding is lenient: a field of the wrong type is absent")
    func lenientDecoding() throws {
        let meta = try decode(
            UIResourceMetadata.self,
            #"{"csp": {"connectDomains": ["https://a.example", 1], "frameDomains": "x"}, "prefersBorder": "yes", "domain": 3}"#
        )
        #expect(meta == UIResourceMetadata(csp: .init(connectDomains: ["https://a.example"])))
        let tool = try decode(
            Tool.self, #"{"name": "t", "inputSchema": {"type": "object"}, "_meta": {"ui": {"resourceUri": 1, "visibility": "app"}}}"#)
        #expect(tool.ui == UIToolMetadata())
        #expect(tool.isVisibleToModel)
        let notObject = try decode(Tool.self, #"{"name": "t", "inputSchema": {"type": "object"}, "_meta": {"ui": "x"}}"#)
        #expect(notObject.ui == nil)
    }

    @Test("Client capabilities: the extension settings of the Client <> Server negotiation example")
    func clientSettings() throws {
        var capabilities = Client.Capabilities()
        #expect(capabilities.ui == nil)
        capabilities.ui = UIExtensionSettings()
        #expect(
            try encoded(capabilities)
                == decode(Value.self, #"{"extensions": {"io.modelcontextprotocol/ui": {"mimeTypes": ["text/html;profile=mcp-app"]}}}"#))
        #expect(capabilities.ui?.supports() == true)
        #expect(capabilities.ui?.supports("text/uri-list") == false)
        capabilities.ui = nil
        #expect(capabilities.extensions == nil)

        let lenient = UIExtensionSettings(extensions: [ExtensionID.ui: ["mimeTypes": ["text/html;profile=mcp-app", 1]]])
        #expect(lenient?.mimeTypes == [UIResource.mimeType])
        #expect(UIExtensionSettings(extensions: [ExtensionID.ui: [:]])?.mimeTypes == [])
        #expect(UIExtensionSettings(extensions: [ExtensionID.tasks: [:]]) == nil)
        for value: Value in [.null, false, true, "ui", []] {
            #expect(UIExtensionSettings(extensions: [ExtensionID.ui: value]) == nil, "\(value)")
        }
    }

    @Test("A data: URL string in _meta.ui is written and read as a string")
    func dataURLStrings() throws {
        func wire(_ value: some Encodable) throws -> Value {
            try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
        }
        var tool = Tool(name: "t", description: nil, inputSchema: ["type": "object"])
        tool.ui = UIToolMetadata(visibility: ["data:,custom", .app])
        #expect(try wire(tool).objectValue?["_meta"] == ["ui": ["visibility": ["data:,custom", "app"]]])
        #expect(tool.ui?.visibility == ["data:,custom", .app])
        #expect(tool.isCallableFromApp)

        var resource = Resource(name: "r", uri: "ui://v")
        resource.ui = UIResourceMetadata(csp: .init(connectDomains: ["data:,x"]), domain: "data:,d")
        #expect(
            try wire(resource).objectValue?["_meta"]
                == ["ui": ["csp": ["connectDomains": ["data:,x"]], "domain": "data:,d"]])
        #expect(resource.ui == UIResourceMetadata(csp: .init(connectDomains: ["data:,x"]), domain: "data:,d"))
    }
}

@Suite("MCP Apps Content Security Policy")
struct AppCSPTests {
    @Test("Without csp, the restrictive default of the specification")
    func restrictiveDefault() {
        #expect(
            UIResourceMetadata.CSP.restrictiveDefault
                == "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; "
                + "img-src 'self' data:; media-src 'self' data:; object-src 'none'; connect-src 'none'")
        #expect(UIResourceMetadata().contentSecurityPolicy == UIResourceMetadata.CSP.restrictiveDefault)
    }

    @Test("With csp, the construction of the specification")
    func construction() {
        let csp = UIResourceMetadata.CSP(
            connectDomains: ["https://api.weather.com", "wss://realtime.service.com"],
            resourceDomains: ["https://cdn.jsdelivr.net", "https://*.cloudflare.com"],
            frameDomains: ["https://www.youtube.com"], baseURIDomains: ["https://cdn.example.com"])
        #expect(
            csp.contentSecurityPolicy
                == "default-src 'none'; "
                + "script-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net https://*.cloudflare.com; "
                + "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net https://*.cloudflare.com; "
                + "connect-src 'self' https://api.weather.com wss://realtime.service.com; "
                + "img-src 'self' data: https://cdn.jsdelivr.net https://*.cloudflare.com; "
                + "font-src 'self' https://cdn.jsdelivr.net https://*.cloudflare.com; "
                + "media-src 'self' data: https://cdn.jsdelivr.net https://*.cloudflare.com; "
                + "frame-src https://www.youtube.com; object-src 'none'; base-uri https://cdn.example.com")
        #expect(
            UIResourceMetadata.CSP().contentSecurityPolicy
                == "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; "
                + "connect-src 'self'; img-src 'self' data:; font-src 'self'; media-src 'self' data:; "
                + "frame-src 'none'; object-src 'none'; base-uri 'self'")
    }

    @Test("An origin that could add a keyword or a directive is dropped")
    func injection() {
        let csp = UIResourceMetadata.CSP(
            connectDomains: [
                "https://ok.example", "https://a.example; script-src *", "'unsafe-eval'", "https://b.example c",
                "https://c.example,d", "\"x\"", "https://d.example\n", "", "https://e.example\u{0}",
            ],
            frameDomains: ["'self'; img-src *"])
        let policy = csp.contentSecurityPolicy
        #expect(policy.contains("connect-src 'self' https://ok.example;"))
        #expect(policy.contains("frame-src 'none';"))
        #expect(!policy.contains("unsafe-eval") && !policy.contains("*") && !policy.contains("b.example"))
    }
}

@Suite("Serving MCP Apps views")
struct AppServerTests {
    private func view(_ uri: String = dashboardURI, html: String = "<!DOCTYPE html><html></html>") throws
        -> UIResource
    {
        try UIResource(
            uri: uri, name: "weather_dashboard", html: html, description: "Interactive weather dashboard view",
            ui: weatherMeta)
    }

    private func server(
        views: [UIResource], listInResources: Bool = true, appResources: [Resource]? = nil, skills: Bool = false
    ) async throws -> WireExchange {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        if let appResources {
            await server.setHandler(for: ListResources.self) { params, _ in
                let start = Int(params.cursor ?? "0") ?? 0
                let end = min(appResources.count, start + 1)
                return .init(
                    resources: Array(appResources[start..<end]), nextCursor: end < appResources.count ? "\(end)" : nil)
            }
            await server.setHandler(for: ReadResource.self) { params, _ in
                guard params.uri == "ui://dynamic" else { throw MCPError.resourceNotFound(uri: params.uri) }
                return .init(contents: [.text("<html>dynamic</html>", uri: params.uri, mimeType: UIResource.mimeType)])
            }
        }
        if skills {
            await server.serveSkills(
                from: InMemorySkillCatalog([
                    try SkillPackage(path: "pdf", files: ["SKILL.md": Data("---\nname: pdf\ndescription: d\n---\n".utf8)])
                ]))
        }
        await server.serveAppResources(views, listsInResources: listInResources)
        let wire = WireExchange(server: server)
        try await wire.start()
        return wire
    }

    private func result(_ wire: WireExchange, _ method: String, _ params: [String: Value] = [:]) async throws -> Value {
        let reply = try await wire.send(statelessMessage(id: 1, method: method, params: params))
        return try #require(reply.first?.objectValue?["result"], "\(reply)")
    }

    private func errorCode(_ wire: WireExchange, _ method: String, _ params: [String: Value] = [:]) async throws -> Int? {
        try await wire.send(statelessMessage(id: 1, method: method, params: params)).first?
            .objectValue?["error"]?.objectValue?["code"]?.intValue
    }

    private func uris(_ page: Value) -> [String] {
        page.objectValue?["resources"]?.arrayValue?.compactMap { $0.objectValue?["uri"]?.stringValue } ?? []
    }

    @Test("A view must have a ui:// URI")
    func validation() throws {
        // The scheme must be lowercase: views are looked up by the exact URI.
        for invalid in ["https://x", "ui://", "ui:x", "skill://a", "UI://Upper", "Ui://x"] {
            #expect(throws: UIResource.ValidationError.self, "\(invalid)") { try view(invalid) }
        }
        #expect(try view("ui://Upper").uri == "ui://Upper")
    }

    @Test("serve APIs advertise extensions with explicit capabilities")
    func serveExtensionsWithExplicitCapabilities() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init())
        await server.serveTasks()
        await server.serveSkills([SkillPackage]())
        await server.serveAppResources([try view()])
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let capabilities = try await result(wire, DiscoverServer.name).objectValue?["capabilities"]
        let extensions = try #require(capabilities?.objectValue?["extensions"]?.objectValue)
        #expect(extensions[ExtensionID.tasks] != nil)
        #expect(extensions[ExtensionID.skills] != nil)
        #expect(extensions[ExtensionID.ui] != nil)
    }

    @Test("server/discover declares the extension and resources")
    func discover() async throws {
        let wire = try await server(views: [try view()])
        defer { Task { await wire.stop() } }
        let capabilities = try await result(wire, DiscoverServer.name).objectValue?["capabilities"]
        expectWire(try #require(capabilities), matches: ["extensions": [ExtensionID.ui: [:]], "resources": [:]])
    }

    @Test("resources/list and resources/read: the meta on the entry and on the content item")
    func listAndRead() async throws {
        let wire = try await server(views: [try view()])
        defer { Task { await wire.stop() } }
        let listed = try await result(wire, ListResources.name)
        let expectedMeta: Value = [
            "ui": [
                "csp": ["connectDomains": ["https://api.openweathermap.org"], "resourceDomains": ["https://cdn.jsdelivr.net"]],
                "prefersBorder": true,
            ]
        ]
        #expect(
            listed.objectValue?["resources"]
                == [
                    [
                        "uri": .string(dashboardURI), "name": "weather_dashboard",
                        "description": "Interactive weather dashboard view", "mimeType": "text/html;profile=mcp-app",
                        "_meta": expectedMeta,
                    ]
                ])
        let read = try await result(wire, ReadResource.name, ["uri": .string(dashboardURI)])
        expectWire(read, matches: ["resultType": "complete", "ttlMs": "<any>", "cacheScope": "<any>"])
        #expect(
            read.objectValue?["contents"]
                == [
                    [
                        "uri": .string(dashboardURI), "mimeType": "text/html;profile=mcp-app",
                        "text": "<!DOCTYPE html><html></html>", "_meta": expectedMeta,
                    ]
                ])
        #expect(try await errorCode(wire, ReadResource.name, ["uri": "ui://unknown"]) == -32602)
    }

    @Test("A blob view is base64-encoded")
    func blob() async throws {
        let html = Data("<html>é</html>".utf8)
        let wire = try await server(views: [try UIResource(uri: "ui://b", name: "b", body: .blob(html))])
        defer { Task { await wire.stop() } }
        let read = try await result(wire, ReadResource.name, ["uri": "ui://b"])
        #expect(
            read.objectValue?["contents"]
                == [["uri": "ui://b", "mimeType": "text/html;profile=mcp-app", "blob": "PGh0bWw+w6k8L2h0bWw+"]])
    }

    @Test("A view's body is the body of its content item")
    func bodyIsContentBody() throws {
        #expect(UIResource.Body.self == Resource.Content.Body.self)
        let view = try UIResource(uri: "ui://b", name: "b", body: .blob(Data("<html>é</html>".utf8)))
        #expect(view.content.body == view.body)
        #expect(
            try wireString(view.content)
                == #"{"blob":"PGh0bWw+w6k8L2h0bWw+","mimeType":"text/html;profile=mcp-app","uri":"ui://b"}"#)
    }

    @Test("The first page has the application's page, the views and the skills; then the application continues")
    func merged() async throws {
        let app = [Resource(name: "one", uri: "app://1"), Resource(name: "two", uri: "app://2")]
        let views = try (1...101).map { try view("ui://v\($0)") }
        let wire = try await server(views: views, appResources: app, skills: true)
        defer { Task { await wire.stop() } }
        let first = try await result(wire, ListResources.name)
        #expect(uris(first) == ["app://1"] + (1...100).map { "ui://v\($0)" } + ["skill://pdf/SKILL.md"])
        var cursor = try #require(first.objectValue?["nextCursor"]?.stringValue)
        #expect(cursor.hasPrefix("mcp-resources:"))
        let second = try await result(wire, ListResources.name, ["cursor": .string(cursor)])
        #expect(uris(second) == ["app://2"])
        cursor = try #require(second.objectValue?["nextCursor"]?.stringValue)
        let third = try await result(wire, ListResources.name, ["cursor": .string(cursor)])
        #expect(uris(third) == ["ui://v101"])
        #expect(third.objectValue?["nextCursor"] == nil)
        #expect(try await errorCode(wire, ListResources.name, ["cursor": "mcp-resources:eyJ4IjpudWxsfQ=="]) == -32602)
    }

    @Test("A cursor with a position that the server cannot advance ends the listing")
    func foreignCursor() async throws {
        // Views only: no application listing and no skills.
        let wire = try await server(views: [try view()])
        defer { Task { await wire.stop() } }
        // {"a": "x", "s": null}: an application page and the skills' first page.
        let cursor = "mcp-resources:" + Data(#"{"a":"x","s":null}"#.utf8).base64EncodedString()
        let page = try await result(wire, ListResources.name, ["cursor": .string(cursor)])
        #expect(uris(page) == [])
        #expect(page.objectValue?["nextCursor"] == nil)
    }

    @Test("Unlisted views are read; other ui:// URIs go to the application; a later view replaces an earlier one")
    func unlistedAndApplication() async throws {
        let views = [try view(html: "old"), try view(html: "new")]
        let wire = try await server(
            views: views, listInResources: false, appResources: [Resource(name: "one", uri: "app://1")])
        defer { Task { await wire.stop() } }
        #expect(uris(try await result(wire, ListResources.name)) == ["app://1"])
        let read = try await result(wire, ReadResource.name, ["uri": .string(dashboardURI)])
        #expect(read.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"] == "new")
        let dynamic = try await result(wire, ReadResource.name, ["uri": "ui://dynamic"])
        #expect(dynamic.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"] == "<html>dynamic</html>")
    }

    /// A skill catalog whose `resources/list` page has caching hints.
    private struct HintedSkillCatalog: SkillCatalog {
        let timeToLive: Duration
        let cacheScope: CacheScope

        func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result { .init(skills: []) }
        func skill(uri: String, context: Server.HandlerContext) async throws -> Skill? { nil }
        func readResource(uri: String, context: Server.HandlerContext) async throws -> ReadResource.Result? { nil }
        func listResources(cursor: String?, context: Server.HandlerContext) async throws -> ListResources.Result {
            .init(
                resources: [Resource(name: "s", uri: "skill://s/SKILL.md")],
                timeToLive: timeToLive,
                cacheScope: cacheScope)
        }
    }

    @Test(
        "A merged page has the shortest ttlMs and is private when any page is",
        arguments: [
            (Duration.milliseconds(3600), CacheScope.public, Duration.milliseconds(60), CacheScope.private),
            (.milliseconds(60), .private, .milliseconds(3600), .public),
        ])
    func mergedCacheHints(application: Duration, applicationScope: CacheScope, skills: Duration, skillsScope: CacheScope)
        async throws
    {
        // The views' page has no hints: it counts with the server's hint.
        let server = Server(
            info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()),
            configuration: .init(cacheHints: [ListResources.name: .init(timeToLive: .milliseconds(7200), scope: .public)]))
        await server.setHandler(for: ListResources.self) { _, _ in
            .init(
                resources: [Resource(name: "one", uri: "app://1")],
                timeToLive: application,
                cacheScope: applicationScope)
        }
        await server.serveSkills(from: HintedSkillCatalog(timeToLive: skills, cacheScope: skillsScope))
        await server.serveAppResources([try view()])
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let page = try await result(wire, ListResources.name)
        #expect(uris(page) == ["app://1", dashboardURI, "skill://s/SKILL.md"])
        #expect(page.objectValue?["ttlMs"] == 60)
        #expect(page.objectValue?["cacheScope"] == "private")
    }

    @Test(
        "An application page without hints counts with the server's hint in a merged page",
        arguments: [
            (nil, 0, "private"), (CacheHint(timeToLive: .milliseconds(600), scope: .public), 600, "public"),
            (CacheHint(timeToLive: .milliseconds(7200), scope: .public), 3600, "public"),
        ])
    func mergedCacheHintsDefault(hint: CacheHint?, ttlMs: Int, cacheScope: String) async throws {
        let server = Server(
            info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()),
            configuration: .init(cacheHints: hint.map { [ListResources.name: $0] } ?? [:]))
        await server.setHandler(for: ListResources.self) { _, _ in
            .init(resources: [Resource(name: "one", uri: "app://1")])
        }
        await server.serveSkills(from: HintedSkillCatalog(timeToLive: .milliseconds(3600), cacheScope: .public))
        await server.serveAppResources([try view()], listsInResources: false)
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let page = try await result(wire, ListResources.name)
        #expect(uris(page) == ["app://1", "skill://s/SKILL.md"])
        #expect(page.objectValue?["ttlMs"] == .int(ttlMs))
        #expect(page.objectValue?["cacheScope"] == .string(cacheScope))
    }

    @Test("The skills merge still works next to the views", arguments: [true, false])
    func skillsNextToViews(listViews: Bool) async throws {
        let wire = try await server(views: [try view()], listInResources: listViews, skills: true)
        defer { Task { await wire.stop() } }
        let listed = try await result(wire, ListResources.name)
        #expect(uris(listed) == (listViews ? [dashboardURI] : []) + ["skill://pdf/SKILL.md"])
        #expect(listed.objectValue?["nextCursor"] == nil)
        let skill = try await result(wire, ReadResource.name, ["uri": "skill://pdf/SKILL.md"])
        #expect(skill.objectValue?["contents"]?.arrayValue?.count == 1)
    }

    @Test("A second serveAppResources replaces the views; the views stay before the skills", arguments: [true, false])
    func replaced(listSecond: Bool) async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        await server.serveAppResources([try view("ui://old")])
        await server.serveSkills(
            from: InMemorySkillCatalog([
                try SkillPackage(path: "pdf", files: ["SKILL.md": Data("---\nname: pdf\ndescription: d\n---\n".utf8)])
            ]))
        await server.serveAppResources([try view("ui://new", html: "new")], listsInResources: listSecond)
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        let listed = try await result(wire, ListResources.name)
        #expect(uris(listed) == (listSecond ? ["ui://new"] : []) + ["skill://pdf/SKILL.md"])
        let read = try await result(wire, ReadResource.name, ["uri": "ui://new"])
        #expect(read.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"] == "new")
        #expect(try await errorCode(wire, ReadResource.name, ["uri": "ui://old"]) == -32602)
    }
}

@Suite("Reading MCP Apps views")
struct AppClientTests {
    private func connect(
        views: [UIResource] = [], configuration: Client.Configuration = .default,
        capabilities: Client.Capabilities = .init(), customize: (Server) async -> Void = { _ in }
    ) async throws -> (Client, Server) {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init(), tools: .init()))
        await customize(server)
        if !views.isEmpty { await server.serveAppResources(views) }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"), capabilities: capabilities, configuration: configuration)
        try await client.connect(transport: clientTransport)
        return (client, server)
    }

    @Test("The HTML and the content item's meta, as text and as a blob")
    func read() async throws {
        let (client, server) = try await connect(views: [
            try UIResource(uri: "ui://t", name: "t", html: "<html>t</html>", ui: weatherMeta),
            try UIResource(uri: "ui://b", name: "b", body: .blob(Data("<html>é</html>".utf8))),
        ])
        defer { Task { await client.disconnect(); await server.stop() } }
        let text = try await client.readAppResource(uri: "ui://t")
        #expect(text.html == "<html>t</html>")
        #expect(text.ui == weatherMeta)
        #expect(text.contentSecurityPolicy == weatherMeta.csp?.contentSecurityPolicy)
        let blob = try await client.readAppResource(uri: "ui://b")
        #expect(blob.html == "<html>é</html>")
        #expect(blob.ui == nil)
        #expect(blob.contentSecurityPolicy == UIResourceMetadata.CSP.restrictiveDefault)
    }

    /// A server whose read has no meta and whose listing has `listed`, over
    /// two pages.
    private func listingOnlyServer(_ server: Server, listed: UIResourceMetadata, content: UIResourceMetadata? = nil) async {
        await server.setHandler(for: ListResources.self) { params, _ in
            var entry = Resource(name: "v", uri: "ui://v", mimeType: UIResource.mimeType)
            entry.ui = listed
            return params.cursor == nil
                ? .init(resources: [Resource(name: "x", uri: "app://x")], nextCursor: "2") : .init(resources: [entry])
        }
        await server.setHandler(for: ReadResource.self) { params, _ in
            var item = Resource.Content.text("<html></html>", uri: params.uri, mimeType: "text/html; profile=mcp-app")
            item.ui = content
            return .init(contents: [item])
        }
    }

    @Test("The content item's meta takes precedence over the listing's")
    func contentWins() async throws {
        let content = UIResourceMetadata(prefersBorder: false)
        let (client, server) = try await connect { await listingOnlyServer($0, listed: weatherMeta, content: content) }
        defer { Task { await client.disconnect(); await server.stop() } }
        var entry = Resource(name: "v", uri: "ui://v")
        entry.ui = weatherMeta
        #expect(try await client.readAppResource(uri: "ui://v", listing: entry).ui == content)
        #expect(try await client.readAppResource(uri: "ui://v").ui == content)
    }

    @Test("Without meta on the content item: the given listing entry, else the server's listing")
    func listingFallback() async throws {
        let (client, server) = try await connect { await listingOnlyServer($0, listed: weatherMeta) }
        defer { Task { await client.disconnect(); await server.stop() } }
        var entry = Resource(name: "v", uri: "ui://v")
        entry.ui = UIResourceMetadata(domain: "given.example")
        #expect(try await client.readAppResource(uri: "ui://v", listing: entry).ui?.domain == "given.example")
        #expect(try await client.readAppResource(uri: "ui://v").ui == weatherMeta)
        let otherEntry = Resource(name: "o", uri: "ui://other", meta: entry.meta)
        #expect(try await client.readAppResource(uri: "ui://v", listing: otherEntry).ui == weatherMeta)
    }

    @Test("A listing that fails gives the view no meta instead of failing the read")
    func listingFails() async throws {
        let (client, server) = try await connect { server in
            await listingOnlyServer(server, listed: weatherMeta)
            await server.setHandler(for: ListResources.self) { _, _ in throw MCPError.internalError("no listing") }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        let view = try await client.readAppResource(uri: "ui://v")
        #expect(view.html == "<html></html>")
        #expect(view.ui == nil)
        #expect(view.contentSecurityPolicy == UIResourceMetadata.CSP.restrictiveDefault)
    }

    @Test("A content item's _meta.ui that is not an object gives no meta; a null one, the listing's")
    func malformedContentMeta() async throws {
        for (ui, expected) in [(Value.int(5), UIResourceMetadata?.none), (.null, weatherMeta)] {
            let (client, server) = try await connect { server in
                await listingOnlyServer(server, listed: weatherMeta)
                await server.setHandler(for: ReadResource.self) { params, _ in
                    var item = Resource.Content.text("<html></html>", uri: params.uri, mimeType: UIResource.mimeType)
                    item.meta = Metadata(fields: ["ui": ui])
                    return .init(contents: [item])
                }
            }
            defer { Task { await client.disconnect(); await server.stop() } }
            var entry = Resource(name: "v", uri: "ui://v")
            entry.ui = weatherMeta
            let given = try await client.readAppResource(uri: "ui://v", listing: entry)
            #expect(given.ui == expected, "\(ui)")
            let found = try await client.readAppResource(uri: "ui://v")
            #expect(found.ui == expected, "\(ui)")
            #expect(found.contentSecurityPolicy == (expected ?? .init()).contentSecurityPolicy)
        }
    }

    @Test("Errors: not a ui:// URI, no content for the URI, another MIME type, no HTML")
    func errors() async throws {
        let (client, server) = try await connect { server in
            await server.setHandler(for: ReadResource.self) { params, _ in
                switch params.uri {
                case "ui://other": return .init(contents: [.text("x", uri: "ui://elsewhere", mimeType: UIResource.mimeType)])
                case "ui://plain": return .init(contents: [.text("x", uri: params.uri, mimeType: "text/html")])
                case "ui://none": return .init(contents: [.text("x", uri: params.uri)])
                default: return .init(contents: [.binary(Data([0xff, 0xfe]), uri: params.uri, mimeType: UIResource.mimeType)])
                }
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        let cases: [(String, AppResourceError.Reason)] = [
            ("https://x", .notUIResource), ("ui://", .notUIResource), ("UI://Upper", .notUIResource),
            ("ui://other", .missingContent),
            ("ui://plain", .unsupportedMIMEType), ("ui://none", .unsupportedMIMEType), ("ui://bytes", .invalidContent),
        ]
        for (uri, reason) in cases {
            do {
                _ = try await client.readAppResource(uri: uri)
                Issue.record("\(uri) was read")
            } catch let error as AppResourceError {
                #expect(error.reason == reason, "\(uri)")
                #expect(error.uri == uri)
            }
        }
    }

    @Test(
        "A malformed content item fails readAppResource with ResultDecodingError",
        arguments: [
            (Value.object([:]), "text"), (["text": "<html></html>", "blob": "PGh0bWw+"], "blob"),
            (["blob": "PGh0bWw+!"], "blob"),
        ] as [(Value, String)])
    func malformedItem(body: Value, key: String) async throws {
        var item = body.objectValue ?? [:]
        item["uri"] = "ui://v"
        item["mimeType"] = .string(UIResource.mimeType)
        let reply: Value = ["contents": [.object(item)]]
        let (client, server) = try await connect { server in
            await server.setHandler(for: RawResult<ReadResource>.self) { _, _ in reply }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        do {
            _ = try await client.readAppResource(uri: "ui://v")
            Issue.record("\(body) was read")
        } catch let error as ResultDecodingError {
            #expect(error.expectedTypeName == String(reflecting: ReadResource.Result.self))
            #expect(codingPath(of: error.underlyingError) == ["contents", "0", key])
        }
    }

    @Test("A blob that is not UTF-8 is invalidContent")
    func blobNotUTF8() async throws {
        let (client, server) = try await connect { server in
            await server.setHandler(for: ReadResource.self) { params, _ in
                .init(contents: [.binary(Data([0xC3, 0x28]), uri: params.uri, mimeType: UIResource.mimeType)])
            }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        do {
            _ = try await client.readAppResource(uri: "ui://v")
            Issue.record("A non-UTF-8 blob was read")
        } catch let error as AppResourceError {
            #expect(error.reason == .invalidContent)
            #expect(error.message == "ui://v has a blob that is not UTF-8")
            #expect(error.description == error.message)
            #expect(error.localizedDescription == error.message)
        }
    }

    @Test("App, skill, task, timeout, and HTTP error types conform to LocalizedError and CustomStringConvertible")
    func errorTypeConformances() {
        let appErr = AppResourceError(.notUIResource, uri: "https://x", message: "bad scheme")
        #expect(appErr.description == "bad scheme")
        #expect(appErr.localizedDescription == "bad scheme")

        let uiValidation = UIResource.ValidationError("not ui://")
        #expect(uiValidation.message == "not ui://")
        #expect(uiValidation.description == "not ui://")
        #expect(uiValidation.localizedDescription == "not ui://")

        let skillValidation = SkillPackage.ValidationError("missing SKILL.md")
        #expect(skillValidation.message == "missing SKILL.md")
        #expect(skillValidation.description == "missing SKILL.md")
        #expect(skillValidation.localizedDescription == "missing SKILL.md")

        let skillVerify = SkillVerificationError(.digestMismatch, uri: "skill://a/SKILL.md", message: "bad hash")
        #expect(skillVerify.description == "bad hash")
        #expect(skillVerify.localizedDescription == "bad hash")

        let cancelled = TaskCancelledError(taskID: "t-1", statusMessage: "user stopped")
        #expect(cancelled.description == "Task t-1 was cancelled: user stopped")
        #expect(cancelled.localizedDescription == "Task t-1 was cancelled: user stopped")

        let timeout = RequestTimeoutError(method: "tools/call", requestID: 7, timeout: .seconds(5))
        #expect(timeout.description == timeout.errorDescription)
        #expect(timeout.localizedDescription == timeout.description)

        let httpStatus = HTTPStatusError(statusCode: 429, headers: ["Set-Cookie": "secret=123"])
        #expect(httpStatus.description == httpStatus.debugDescription)
        #expect(httpStatus.description.contains("429"))
        #expect(httpStatus.description.contains("Set-Cookie"))
        #expect(httpStatus.localizedDescription == "Too many requests")
        #expect(!httpStatus.description.contains("secret=123"))
    }

    @Test("The view MIME type: case, whitespace, quotes and other parameters")
    func mimeType() {
        for valid in [
            "text/html;profile=mcp-app", "text/html; profile=mcp-app", "TEXT/HTML;Profile=\"mcp-app\"",
            "text/html;charset=utf-8;profile=mcp-app", "text/html ; profile = mcp-app",
        ] {
            #expect(Client.isViewMimeType(valid), "\(valid)")
        }
        for invalid in [
            "text/html", "text/plain;profile=mcp-app", "text/html;profile=MCP-APP", "text/html;profile=mcp-app2",
            "text/html;profile", "",
        ] {
            #expect(!Client.isViewMimeType(invalid), "\(invalid)")
        }
    }

    @Test("A handler reads the client's settings", arguments: [false, true])
    func clientSettings(handshake: Bool) async throws {
        var capabilities = Client.Capabilities()
        capabilities.ui = UIExtensionSettings()
        let (client, server) = try await connect(
            configuration: handshake ? .handshake : .default, capabilities: capabilities
        ) { server in
            await server.setHandler(for: ListTools.self) { _, context in
                var tool = Tool(name: "weather", description: "Weather", inputSchema: ["type": "object"])
                if context.clientUISettings?.supports() == true {
                    tool.ui = UIToolMetadata(resourceURI: dashboardURI)
                }
                return .init(tools: [tool])
            }
            await server.setHandler(for: CallTool.self) { _, _ in .init(content: [.text("sunny")]) }
        }
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(try await client.listTools().tools.first?.ui?.resourceURI == dashboardURI)
    }
}
