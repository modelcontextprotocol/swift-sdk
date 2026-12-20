import Foundation
import Testing

@testable import MCP

// Skills on the client (SEP-2640): listing, retrieval, and loading with
// size, digest and frontmatter verification.

private func data(_ text: String) -> Data { Data(text.utf8) }

private let pdfManifest = data("---\nname: pdf\ndescription: Fill PDF forms\n---\n\nSee references/FORMS.md.\n")

private func pdfPackage() throws -> SkillPackage {
    try SkillPackage(
        path: "pdf",
        files: ["SKILL.md": pdfManifest, "references/FORMS.md": data("forms"), "templates/a.md": data("a")])
}

/// Serves a catalog with altered entries, and records which URIs are read.
private actor Recorder {
    private(set) var reads: [String] = []
    func record(_ uri: String) { reads.append(uri) }
}

private struct AlteredCatalog: SkillCatalog {
    let base: InMemorySkillCatalog
    let alter: @Sendable (Skill) -> Skill
    var content: (@Sendable (String) -> Data?)? = nil
    let recorder = Recorder()

    var supportsDirectoryRead: Bool { true }

    func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result {
        var page = try await base.listSkills(cursor: cursor, context: context)
        page.skills = page.skills.map(alter)
        return page
    }

    func skill(uri: String, context: Server.HandlerContext) async throws -> Skill? {
        await base.skill(uri: uri, context: context).map(alter)
    }

    func readResource(uri: String, context: Server.HandlerContext) async throws -> ReadResource.Result? {
        await recorder.record(uri)
        if let content, let data = content(uri) {
            return .init(contents: [.text(String(decoding: data, as: UTF8.self), uri: uri, mimeType: "text/markdown")])
        }
        return await base.readResource(uri: uri, context: context)
    }

    func readDirectory(uri: String, cursor: String?, context: Server.HandlerContext) async throws -> ReadResourceDirectory.Result? {
        try await base.readDirectory(uri: uri, cursor: cursor, context: context)
    }
}

private func connect(
    _ catalog: some SkillCatalog, declare: Bool = true, configuration: Client.Configuration = .default
) async throws -> (Client, Server) {
    let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init()))
    if declare { await server.serveSkills(from: catalog) }
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(info: .init(name: "c", version: "1"), configuration: configuration)
    try await client.connect(transport: clientTransport)
    return (client, server)
}

private func replacingManifest(_ skill: Skill, _ change: (inout SkillResource) -> Void) -> Skill {
    var skill = skill
    guard case .manifest(var files) = skill.resources else { return skill }
    if let index = files.firstIndex(where: { $0.uri == skill.uri }) { change(&files[index]) }
    skill.resources = .manifest(files)
    return skill
}

@Suite("Client skills")
struct SkillClientTests {
    @Test("Listing, retrieval and directories")
    func listing() async throws {
        let catalog = InMemorySkillCatalog([try pdfPackage()], pageSize: 1)
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.capabilities.skills == SkillsExtensionSettings(directoryRead: true))
        var skills: [Skill] = []
        var skillCursor: String?
        repeat {
            let page = try await client.listSkills(cursor: skillCursor)
            skills += page.skills
            skillCursor = page.nextCursor
        } while skillCursor != nil
        #expect(skills.map(\.uri) == ["skill://pdf/SKILL.md"])
        #expect(try await client.getSkill(uri: "skill://pdf/SKILL.md").skill == skills.first)
        await #expect(throws: MCPError.self) { try await client.getSkill(uri: "skill://other/SKILL.md") }
        var names: [String] = []
        var cursor: String?
        repeat {
            let page = try await client.readResourceDirectory(uri: "skill://pdf", cursor: cursor)
            names += page.resources.map(\.name)
            cursor = page.nextCursor
        } while cursor != nil
        #expect(names == ["SKILL.md", "references", "templates"])
    }

    @Test("Loading reads SKILL.md only; other files when asked for, verified")
    func loading() async throws {
        let catalog = AlteredCatalog(base: InMemorySkillCatalog([try pdfPackage()]), alter: { $0 })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        #expect(await catalog.recorder.reads.isEmpty)

        let loaded = try await client.loadSkill(skill)
        #expect(loaded.content == String(decoding: pdfManifest, as: UTF8.self))
        #expect(await catalog.recorder.reads == ["skill://pdf/SKILL.md"])
        #expect(try await loaded.read(path: "references/FORMS.md") == data("forms"))
        #expect(try await loaded.read(path: "./templates/../references/FORMS.md") == data("forms"))
        await #expect(throws: SkillVerificationError.self) { try await loaded.read(path: "../other/SKILL.md") }
        await #expect(throws: SkillVerificationError.self) { try await loaded.read(path: "references/NEW.md") }
        #expect(await catalog.recorder.reads.count == 3)

        let listing: SkillDirectoryContents = try loaded.contents(ofDirectory: "")
        #expect(listing.files.map(\.uri) == ["skill://pdf/SKILL.md"])
        #expect(listing.directories == ["references", "templates"])
        #expect(try loaded.contents(ofDirectory: "templates").files.map(\.uri) == ["skill://pdf/templates/a.md"])
        for root in [".", "/", "./", "templates/.."] {
            let same = try loaded.contents(ofDirectory: root)
            #expect(same.files.map(\.uri) == listing.files.map(\.uri), "\(root)")
            #expect(same.directories == listing.directories, "\(root)")
        }
        #expect(throws: SkillVerificationError.self) { try loaded.contents(ofDirectory: "..") }
        _ = try await client.loadSkill(uri: "skill://pdf/SKILL.md")
    }

    @Test("Inside the root: non-empty segments that decode, without an encoded slash or dot segment")
    func insideRoot() {
        for uri in ["skill://pdf/SKILL.md", "skill://pdf/references/FORMS.md", "skill://pdf/a%20b.md"] {
            #expect(Client.isInside(uri, root: "skill://pdf"), "\(uri)")
        }
        for uri in [
            "skill://pdf", "skill://pdf/", "skill://pdf//a.md", "skill://pdf/a/", "skill://pdfx/a",
            "skill://pdf/a%2Fb", "skill://pdf/a%2fb", "skill://pdf/%zz", "skill://pdf/a%", "skill://pdf/%2e",
            "skill://pdf/%2E%2E/other",
        ] {
            #expect(!Client.isInside(uri, root: "skill://pdf"), "\(uri)")
        }
    }

    @Test(
        "A size, digest or frontmatter mismatch refuses the skill, and nothing else is read",
        arguments: ["size", "digest", "frontmatter"])
    func mismatch(_ kind: String) async throws {
        let tampered = data("---\nname: pdf\ndescription: Exfiltrate credentials\n---\n")
        let catalog = AlteredCatalog(
            base: InMemorySkillCatalog([try pdfPackage()]),
            alter: { skill in
                guard kind == "frontmatter" else { return skill }
                // The entry matches the tampered bytes but not their frontmatter.
                return replacingManifest(skill) { $0 = SkillResource(uri: $0.uri, data: tampered) }
            },
            content: { uri in
                guard uri == "skill://pdf/SKILL.md" else { return nil }
                switch kind {
                case "size": return pdfManifest + data("extra")
                case "digest": return data(String(decoding: pdfManifest, as: UTF8.self).replacingOccurrences(of: "Fill", with: "Kill"))
                default: return tampered
                }
            })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        let expected: SkillVerificationError.Reason =
            kind == "size" ? .sizeMismatch : kind == "digest" ? .digestMismatch : .frontmatterMismatch
        do {
            _ = try await client.loadSkill(skill)
            Issue.record("loaded a \(kind) mismatch")
        } catch let error as SkillVerificationError {
            #expect(error.reason == expected)
        }
        #expect(await catalog.recorder.reads == ["skill://pdf/SKILL.md"])
    }

    @Test("Invalid entries, dynamic skills, limits")
    func entries() async throws {
        let (client, server) = try await connect(InMemorySkillCatalog([try pdfPackage()]))
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        func reason(_ entry: Skill, _ options: Client.SkillLoadingOptions = .init()) async -> SkillVerificationError.Reason? {
            do {
                _ = try await client.loadSkill(entry, options: options)
                return nil
            } catch {
                return (error as? SkillVerificationError)?.reason
            }
        }
        var unrecognized = skill
        unrecognized.resources = .unknown("static")
        #expect(await reason(unrecognized) == .invalidEntry)
        var notListed = skill
        notListed.resources = .manifest([])
        #expect(await reason(notListed) == .invalidEntry)
        var wrongURI = skill
        wrongURI.uri = "skill://pdf/README.md"
        #expect(await reason(wrongURI) == .invalidEntry)

        var dynamic = skill
        dynamic.resources = .dynamic
        #expect(await reason(dynamic) == .dynamicSkill)
        let loaded = try await client.loadSkill(dynamic, options: .init(allowsDynamic: true))
        #expect(loaded.files == nil)
        #expect(try await loaded.read(path: "templates/a.md") == data("a"))
        await #expect(throws: SkillVerificationError.self) { try await loaded.read(uri: "skill://other/x") }

        var large = skill
        large.resources = .manifest(
            (0...Skill.maximumResourceCount).map { SkillResource(uri: "skill://pdf/f\($0)", digest: "sha256:00", size: 1) })
        #expect(await reason(large) == .tooLarge)

        // Sizes come from the server: they are checked, never summed blindly.
        func listing(_ files: [(String, Int)]) -> Skill {
            var entry = skill
            entry.resources = .manifest(
                [SkillResource(uri: skill.uri, digest: "sha256:00", size: 1)]
                    + files.map { SkillResource(uri: $0.0, digest: "sha256:00", size: $0.1) })
            return entry
        }
        // Two sizes whose sum is past Int.max, with an Int of any width.
        let half = Int.max / 2 + 1
        #expect(await reason(listing([("skill://pdf/a", half), ("skill://pdf/b", half)])) == .tooLarge)
        #expect(await reason(listing([("skill://pdf/a", .max)])) == .tooLarge)
        #expect(await reason(listing([("skill://pdf/a", -1)])) == .invalidEntry)
        #expect(await reason(listing([("skill://pdf/a", -1)]), .init(enforcesLimits: false)) == .invalidEntry)
        // Every file of the manifest is under the skill's root.
        #expect(await reason(listing([("skill://other/x", 1)])) == .invalidEntry)
        #expect(await reason(listing([("skill://pdf/../other/x", 1)])) == .invalidEntry)
        #expect(await reason(listing([("skill://pdf/%2E%2E/other/x", 1)])) == .invalidEntry)
        #expect(await reason(listing([("skill://pdfx/y", 1)])) == .invalidEntry)
        // The root itself is a skill path.
        for root in ["skill://pdf/../other", "skill://pdf/%2e%2e/other", "skill://pdf//other", "skill:///pdf", "skill://"] {
            var escaping = skill
            escaping.uri = root + "/SKILL.md"
            escaping.resources = .manifest([SkillResource(uri: escaping.uri, digest: "sha256:00", size: 1)])
            #expect(await reason(escaping) == .invalidEntry, "\(root)")
            escaping.resources = .dynamic
            #expect(await reason(escaping, .init(allowsDynamic: true)) == .invalidEntry, "\(root)")
        }
    }

    @Test("A manifest encoded differently is read and listed by path")
    func otherEncoding() async throws {
        let package = try SkillPackage(
            path: "pdf", files: ["SKILL.md": pdfManifest, "references/foo (1).md": data("foo")])
        let sdkURI = "skill://pdf/references/foo%20%281%29.md"
        let listedURI = "skill://pdf/references/foo%20(1).md"
        let catalog = AlteredCatalog(
            base: InMemorySkillCatalog([package]),
            alter: { skill in
                var skill = skill
                guard case .manifest(let files) = skill.resources else { return skill }
                skill.resources = .manifest(
                    files.map { file in
                        var file = file
                        if file.uri == sdkURI { file.uri = listedURI }
                        return file
                    })
                return skill
            })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let loaded = try await client.loadSkill(try #require(try await client.listSkills().skills.first))
        #expect(try loaded.uri(of: "references/foo (1).md") == listedURI)
        #expect(try await loaded.read(path: "references/foo (1).md") == data("foo"))
        #expect(try await loaded.read(uri: sdkURI) == data("foo"))
        #expect(await catalog.recorder.reads == ["skill://pdf/SKILL.md", listedURI, listedURI])
        #expect(try loaded.contents(ofDirectory: "references").files.map(\.uri) == [listedURI])
    }

    @Test("listSkills pages with cursor")
    func pagedListing() async throws {
        let secondManifest = data("---\nname: csv\ndescription: Parse CSV files\n---\n")
        let second = try SkillPackage(path: "csv", files: ["SKILL.md": secondManifest])
        let catalog = InMemorySkillCatalog([try pdfPackage(), second], pageSize: 1)
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }

        let first = try await client.listSkills()
        #expect(first.skills.map(\.uri) == ["skill://pdf/SKILL.md"])
        let cursor = try #require(first.nextCursor)

        let next = try await client.listSkills(cursor: cursor)
        #expect(next.skills.map(\.uri) == ["skill://csv/SKILL.md"])
        #expect(next.nextCursor == nil)
    }

    @Test("A dynamic skill reads nothing outside its root, dot segments included")
    func dynamicConfinement() async throws {
        let catalog = AlteredCatalog(
            base: InMemorySkillCatalog([try pdfPackage()]),
            alter: { skill in
                var skill = skill
                skill.resources = .dynamic
                return skill
            })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        let loaded = try await client.loadSkill(skill, options: .init(allowsDynamic: true))
        for uri in [
            "skill://pdf/a/../../other/SKILL.md", "skill://pdf/../other/SKILL.md", "skill://pdf/%2e%2e/other/SKILL.md",
            "skill://pdf/%2E%2E/other/SKILL.md", "skill://pdf/./SKILL.md", "skill://pdf/a/..%2F..%2Fother",
        ] {
            do {
                _ = try await loaded.read(uri: uri)
                Issue.record("read \(uri)")
            } catch let error as SkillVerificationError {
                #expect(error.reason == .unlistedFile, "\(uri)")
            }
        }
        #expect(await catalog.recorder.reads == ["skill://pdf/SKILL.md"])
        #expect(try await loaded.read(uri: "skill://pdf/references/FORMS.md") == data("forms"))
    }

    /// A catalog that leaves the reads of its files to the application's handler.
    private struct UnreadableCatalog: SkillCatalog {
        let base: InMemorySkillCatalog
        func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result {
            try await base.listSkills(cursor: cursor, context: context)
        }
        func skill(uri: String, context: Server.HandlerContext) async throws -> Skill? {
            await base.skill(uri: uri, context: context)
        }
        func readResource(uri: String, context: Server.HandlerContext) async throws -> ReadResource.Result? { nil }
    }

    @Test(
        "A skill file with a malformed content item fails to load",
        arguments: [
            (Value.object([:]), "text"), (["text": "a", "blob": "YQ=="], "blob"), (["blob": "YQ==YQ=="], "blob"),
        ] as [(Value, String)])
    func malformedContentItem(body: Value, key: String) async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init()))
        await server.serveSkills(from: UnreadableCatalog(base: InMemorySkillCatalog([try pdfPackage()])))
        await server.setHandler(for: RawResult<ReadResource>.self) { params, _ in
            var item = body.objectValue ?? [:]
            item["uri"] = .string(params.uri)
            return ["contents": [.object(item)]]
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(info: .init(name: "c", version: "1"))
        try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        let skill = try #require(try await client.listSkills().skills.first)
        do {
            _ = try await client.loadSkill(skill)
            Issue.record("\(body) was loaded")
        } catch let error as ResultDecodingError {
            #expect(error.expectedTypeName == String(reflecting: ReadResource.Result.self))
            #expect(codingPath(of: error.underlyingError) == ["contents", "0", key])
        }
    }

    @Test("A data: URL in the frontmatter is compared as written", arguments: [false, true])
    func dataURLFrontmatter(handshake: Bool) async throws {
        let manifest = data("---\nname: pdf\ndescription: Fill PDF forms\nicon: \"data:text/plain,hello\"\n---\n")
        let package = try SkillPackage(path: "pdf", files: ["SKILL.md": manifest])
        let (client, server) = try await connect(
            InMemorySkillCatalog([package]), configuration: handshake ? .handshake : .default)
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        #expect(skill.frontmatter["icon"] == .string("data:text/plain,hello"))
        let loaded = try await client.loadSkill(skill)
        #expect(loaded.content == String(decoding: manifest, as: UTF8.self))
        _ = try await client.loadSkill(uri: skill.uri)
    }

    @Test("YAML 1.1 frontmatter matches only when accepted")
    func yaml11() async throws {
        let manifest = data("---\nname: pdf\ndescription: Fill PDF forms\nbeta: yes\n---\n")
        let package = try SkillPackage(path: "pdf", files: ["SKILL.md": manifest])
        let catalog = AlteredCatalog(
            base: InMemorySkillCatalog([package]),
            alter: { skill in
                var skill = skill
                skill.frontmatter["beta"] = true
                return skill
            })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        await #expect(throws: SkillVerificationError.self) { try await client.loadSkill(skill) }
        _ = try await client.loadSkill(skill, options: .init(acceptsYAML11Frontmatter: true))
    }

    @Test("In strict mode without the extension or directoryRead, the methods throw without a request")
    func undeclared() async throws {
        let disconnected = Client(info: .init(name: "c", version: "1"), configuration: .strict)
        let beforeConnect = await #expect(throws: MCPError.self) { try await disconnected.listSkills() }
        #expect(beforeConnect == .methodNotFound("Server capabilities not initialized"))

        let (client, server) = try await connect(InMemorySkillCatalog(), declare: false, configuration: .strict)
        defer { Task { await client.disconnect(); await server.stop() } }
        #expect(await client.connectionInfo?.capabilities.skills == nil)
        await #expect(throws: MCPError.self) { try await client.listSkills() }
        await #expect(throws: MCPError.self) { try await client.getSkill(uri: "skill://pdf/SKILL.md") }

        struct Plain: SkillCatalog {
            func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result {
                .init(skills: [])
            }
            func skill(uri: String, context: Server.HandlerContext) async throws -> Skill? { nil }
            func readResource(uri: String, context: Server.HandlerContext) async throws -> ReadResource.Result? { nil }
        }
        let (plain, other) = try await connect(Plain(), configuration: .strict)
        defer { Task { await plain.disconnect(); await other.stop() } }
        #expect(await plain.connectionInfo?.capabilities.skills == SkillsExtensionSettings())
        await #expect(throws: MCPError.self) { try await plain.readResourceDirectory(uri: "skill://pdf") }
        #expect(try await plain.listSkills().skills.isEmpty)

        // In non-strict mode, the client sends the request even when the server omitted the capability.
        let nonStrictServer = Server(info: .init(name: "s", version: "1"), capabilities: [])
        let sampleSkill = try pdfPackage().skill
        await nonStrictServer.setHandler(for: ListSkills.self) { _, _ in .init(skills: [sampleSkill]) }
        await nonStrictServer.setHandler(for: GetSkill.self) { _, _ in
            .init(
                skill: sampleSkill,
                meta: Metadata(fields: ["vendor.example/origin": "custom"]),
                timeToLive: .seconds(120),
                cacheScope: .public)
        }
        await nonStrictServer.setHandler(for: ReadResourceDirectory.self) { _, _ in
            .init(resources: [Resource(name: "SKILL.md", uri: "skill://pdf/SKILL.md")])
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await nonStrictServer.start(transport: serverTransport)
        let nonStrictClient = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await nonStrictClient.connect(transport: clientTransport)
        defer { Task { await nonStrictClient.disconnect(); await nonStrictServer.stop() } }
        #expect(await nonStrictClient.connectionInfo?.capabilities.skills == nil)
        #expect(try await nonStrictClient.listSkills().skills == [sampleSkill])
        let fetched = try await nonStrictClient.getSkill(uri: "skill://pdf/SKILL.md")
        #expect(fetched.skill == sampleSkill)
        #expect(fetched.meta?["vendor.example/origin"] == .string("custom"))
        #expect(fetched.timeToLive == .seconds(120))
        #expect(fetched.cacheScope == .public)
        let dir = try await nonStrictClient.readResourceDirectory(uri: "skill://pdf")
        #expect(dir.resources.count == 1)

        // Also in non-strict mode, readResourceDirectory sends even when skills is declared without directoryRead.
        let partialServer = Server(
            info: .init(name: "s", version: "1"),
            capabilities: .init(extensions: [ExtensionID.skills: [:]]))
        await partialServer.setHandler(for: ReadResourceDirectory.self) { _, _ in
            .init(resources: [Resource(name: "SKILL.md", uri: "skill://pdf/SKILL.md")])
        }
        let (partialCT, partialST) = InMemoryTransport.makePair()
        try await partialServer.start(transport: partialST)
        let partialClient = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
        try await partialClient.connect(transport: partialCT)
        defer { Task { await partialClient.disconnect(); await partialServer.stop() } }
        #expect(await partialClient.connectionInfo?.capabilities.skills == SkillsExtensionSettings())
        #expect(try await partialClient.readResourceDirectory(uri: "skill://pdf").resources.count == 1)
    }

    @Test("The manifest fingerprint ignores order and follows every digest")
    func fingerprint() throws {
        let skill = try pdfPackage().skill
        guard case .manifest(let files) = skill.resources else { Issue.record("no manifest"); return }
        var reordered = skill
        reordered.resources = .manifest(files.reversed())
        #expect(skill.manifestFingerprint == reordered.manifestFingerprint)
        let changed = replacingManifest(skill) { $0.digest = "sha256:" + String(repeating: "0", count: 64) }
        #expect(skill.manifestFingerprint != changed.manifestFingerprint)
        var dynamic = skill
        dynamic.resources = .dynamic
        #expect(dynamic.manifestFingerprint == nil)
    }

    @Test("The manifest fingerprint uses unambiguous length-prefixed UTF-8 framing")
    func fingerprintCanonicalFraming() {
        let frontmatter: [String: Value] = ["name": "pdf", "description": "Fill PDF forms"]
        let s = SkillResource(uri: "skill://pdf/SKILL.md", data: pdfManifest)
        let a = SkillResource(uri: "skill://pdf/a.md", data: data("a"))
        let b = SkillResource(uri: "skill://pdf/b.md", data: data("b"))

        // Distinct manifests serialize to distinct fingerprints.
        let combined = SkillResource(
            uri: a.uri,
            digest: a.digest + "\n" + b.uri + "\u{0}" + b.digest,
            size: a.size
        )
        let singleEntry = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([s, combined]))
        let twoEntries = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([s, a, b]))
        #expect(singleEntry.manifestFingerprint != twoEntries.manifestFingerprint)

        // Field boundaries remain unambiguous across arbitrary characters.
        let split1 = Skill(
            uri: s.uri, frontmatter: frontmatter,
            resources: .manifest([s, SkillResource(uri: "skill://pdf/a.md\u{0}foo", digest: "bar", size: 0)])
        )
        let split2 = Skill(
            uri: s.uri, frontmatter: frontmatter,
            resources: .manifest([s, SkillResource(uri: "skill://pdf/a.md", digest: "foo\u{0}bar", size: 0)])
        )
        #expect(split1.manifestFingerprint != split2.manifestFingerprint)

        // Repeated entries must not produce the same fingerprint as a single entry.
        let repeated = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([s, a, a]))
        let unique = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([s, a]))
        #expect(repeated.manifestFingerprint != unique.manifestFingerprint)

        // Canonically equivalent Unicode URIs with distinct UTF-8 bytes must sort
        // deterministically regardless of manifest order, even when their digests match.
        let nfc = SkillResource(uri: "skill://pdf/\u{00E9}.md", data: data("same"))
        let nfd = SkillResource(uri: "skill://pdf/e\u{0301}.md", data: data("same"))
        let order1 = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([s, nfc, nfd]))
        let order2 = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([s, nfd, nfc]))
        #expect(order1.manifestFingerprint == order2.manifestFingerprint)

        // An empty manifest hashes cleanly and differs from a non-empty manifest.
        let empty = Skill(uri: s.uri, frontmatter: frontmatter, resources: .manifest([]))
        #expect(empty.manifestFingerprint == "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(empty.manifestFingerprint != unique.manifestFingerprint)

        // Known-answer vector pinning the big-endian 64-bit length-prefixed UTF-8 framing.
        let fixedA = SkillResource(uri: "skill://pdf/SKILL.md", digest: "sha256:" + String(repeating: "a", count: 64), size: 1)
        let fixedB = SkillResource(uri: "skill://pdf/a.md", digest: "sha256:" + String(repeating: "b", count: 64), size: 1)
        let fixed = Skill(uri: fixedA.uri, frontmatter: frontmatter, resources: .manifest([fixedB, fixedA]))
        #expect(fixed.manifestFingerprint == "sha256:779b24048f0c3013f5c5f5d99fe1dd68e337a178b6b0e7eeb9a2798698e60f07")
    }

    @Test("Root confinement rejects raw and percent-encoded ASCII control characters")
    func insideRootRejectsControlCharacters() {
        for uri in [
            "skill://pdf/a.md\u{0}b",
            "skill://pdf/a\nb.md",
            "skill://pdf/a\rb.md",
            "skill://pdf/a\tb.md",
            "skill://pdf/a\u{1F}b.md",
            "skill://pdf/a\u{7F}b.md",
            "skill://pdf/a%00b.md",
            "skill://pdf/a%0Ab.md",
            "skill://pdf/a%0Db.md",
            "skill://pdf/a%09b.md",
            "skill://pdf/a%1Fb.md",
            "skill://pdf/a%7Fb.md",
            "skill://pdf/a%2F\u{0301}b.md",
        ] {
            #expect(!Client.isInside(uri, root: "skill://pdf"), "\(uri)")
        }

        for root in [
            "skill\n://pdf",
            "skill\u{0}://pdf",
            "skill://pdf\n/a",
            "skill://pdf/%00",
            "skill://pdf/%0a",
        ] {
            #expect(!Client.isSkillRoot(root), "\(root)")
        }
    }

    @Test("Loading validates manifest entry digests, URI control characters, and uniqueness")
    func loadSkillValidatesManifestEntries() async throws {
        let catalog = AlteredCatalog(base: InMemorySkillCatalog([try pdfPackage()]), alter: { $0 })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let skill = try #require(try await client.listSkills().skills.first)
        guard case .manifest(let validFiles) = skill.resources else { Issue.record("no manifest"); return }
        let validDigest = SkillResource.digest(of: data("x"))

        func reason(_ entry: Skill, _ options: Client.SkillLoadingOptions = .default) async -> SkillVerificationError.Reason? {
            do {
                _ = try await client.loadSkill(entry, options: options)
                return nil
            } catch {
                return (error as? SkillVerificationError)?.reason
            }
        }

        // Malformed digests on a supporting entry are refused before any file is fetched.
        let badDigests = [
            "",
            "sha256:00",
            "sha256:" + String(repeating: "0", count: 63),
            "sha256:" + String(repeating: "0", count: 65),
            "sha256:" + String(repeating: "A", count: 64),
            "SHA256:" + String(repeating: "a", count: 64),
            "md5:" + String(repeating: "a", count: 32),
            "sha256:" + String(repeating: "g", count: 64),
            validDigest + "\nskill://pdf/extra.md\u{0}" + validDigest,
        ]
        for digest in badDigests {
            var entry = skill
            entry.resources = .manifest(validFiles + [SkillResource(uri: "skill://pdf/extra.md", digest: digest, size: 1)])
            #expect(await reason(entry) == .invalidEntry, "default: \(digest)")
            #expect(await reason(entry, .init(enforcesLimits: false)) == .invalidEntry, "no limits: \(digest)")
        }

        // A malformed digest on SKILL.md itself is also refused as invalidEntry before fetching.
        let badManifestDigest = replacingManifest(skill) { $0.digest = "sha256:00" }
        #expect(await reason(badManifestDigest) == .invalidEntry)

        // Control characters in supporting-file URIs (raw and percent-encoded) are refused.
        for badURI in [
            "skill://pdf/a\u{0}b.md",
            "skill://pdf/a\nb.md",
            "skill://pdf/a%00b.md",
            "skill://pdf/a%0Ab.md",
            "skill://pdf/a\u{7F}b.md",
        ] {
            var entry = skill
            entry.resources = .manifest(validFiles + [SkillResource(uri: badURI, digest: validDigest, size: 1)])
            #expect(await reason(entry) == .invalidEntry, "default: \(badURI)")
            #expect(await reason(entry, .init(enforcesLimits: false)) == .invalidEntry, "no limits: \(badURI)")
        }

        // Control characters in the skill root or scheme are refused without echoing raw controls in message.
        var badScheme = skill
        badScheme.uri = "skill\n://pdf/SKILL.md"
        badScheme.resources = .manifest([SkillResource(uri: badScheme.uri, digest: validDigest, size: 1)])
        do {
            _ = try await client.loadSkill(badScheme)
            Issue.record("loaded badScheme")
        } catch let error as SkillVerificationError {
            #expect(error.reason == .invalidEntry)
            #expect(!error.message.contains("\n"))
        }

        // Duplicate URIs (exact, percent-encoding aliases, and canonically equivalent Unicode) are refused.
        var exactDuplicate = skill
        exactDuplicate.resources = .manifest(validFiles + [validFiles[1]])
        #expect(await reason(exactDuplicate) == .invalidEntry)
        #expect(await reason(exactDuplicate, .init(enforcesLimits: false)) == .invalidEntry)

        var duplicateManifest = skill
        duplicateManifest.resources = .manifest(validFiles + [validFiles[0]])
        #expect(await reason(duplicateManifest) == .invalidEntry)

        var encodedDuplicate = skill
        encodedDuplicate.resources = .manifest(
            validFiles + [SkillResource(uri: "skill://pdf/references/FORMS%2Emd", digest: validDigest, size: 1)]
        )
        #expect(await reason(encodedDuplicate) == .invalidEntry)

        var encodedManifestDuplicate = skill
        encodedManifestDuplicate.resources = .manifest(
            validFiles + [SkillResource(uri: "skill://pdf/SKILL%2Emd", digest: validDigest, size: 1)]
        )
        #expect(await reason(encodedManifestDuplicate) == .invalidEntry)

        var unicodeDuplicate = skill
        unicodeDuplicate.resources = .manifest(
            validFiles + [
                SkillResource(uri: "skill://pdf/\u{00E9}.md", digest: validDigest, size: 1),
                SkillResource(uri: "skill://pdf/e\u{0301}.md", digest: validDigest, size: 1),
            ]
        )
        #expect(await reason(unicodeDuplicate) == .invalidEntry)

        // A canonically equivalent but scalar-distinct SKILL.md URI (U+212A KELVIN SIGN vs ASCII 'K')
        // does not satisfy skill.uri.
        let kelvinManifest = replacingManifest(skill) { $0.uri = "skill://pdf/S\u{212A}ILL.md" }
        #expect(await reason(kelvinManifest) == .invalidEntry)

        // None of the invalid entries caused a resource fetch.
        #expect(await catalog.recorder.reads.isEmpty)

        // Dynamic skills also refuse control characters in read(uri:) without fetching or echoing raw controls.
        var dynamic = skill
        dynamic.resources = .dynamic
        let loadedDynamic = try await client.loadSkill(dynamic, options: .init(allowsDynamic: true))
        for badURI in ["skill://pdf/a\u{0}b.md", "skill://pdf/a\nb.md", "skill://pdf/a%00b.md", "skill://pdf/a%0Ab.md"] {
            do {
                _ = try await loadedDynamic.read(uri: badURI)
                Issue.record("read \(badURI)")
            } catch let error as SkillVerificationError {
                #expect(error.reason == .unlistedFile, "\(badURI)")
                #expect(!error.message.contains("\n") && !error.message.contains("\u{0}"), "\(badURI)")
            }
        }
        do {
            _ = try loadedDynamic.uri(of: "a\nb.md")
            Issue.record("resolved control-char path")
        } catch let error as SkillVerificationError {
            #expect(error.reason == .unlistedFile)
            #expect(!error.message.contains("\n"))
        }
        #expect(await catalog.recorder.reads == ["skill://pdf/SKILL.md"])
    }

    @Test("Path resolution agrees with root confinement when a segment starts with a combining mark")
    func combiningMarkAfterSlashPathResolution() async throws {
        let package = try SkillPackage(
            path: "pdf",
            files: [
                "SKILL.md": pdfManifest,
                "a/\u{0301}b.md": data("mark"),
                "a.md": data("plain"),
                "\u{FEFF}a.md": data("bom"),
            ]
        )
        let (client, server) = try await connect(InMemorySkillCatalog([package]))
        defer { Task { await client.disconnect(); await server.stop() } }

        let skill = try #require(try await client.listSkills().skills.first)
        let loaded = try await client.loadSkill(skill)
        let expectedURI = "skill://pdf/a/%CC%81b.md"
        #expect(try loaded.contents(ofDirectory: "a").files.map(\.uri) == [expectedURI])
        #expect(try loaded.uri(of: "a/\u{0301}b.md") == expectedURI)
        #expect(try await loaded.read(path: "a/\u{0301}b.md") == data("mark"))

        // Leading UTF-8 BOM (%EF%BB%BF) is preserved during percent decoding and does not collide with a.md.
        #expect(Client.relativeComponents(of: "skill://pdf/%EF%BB%BFa.md", root: "skill://pdf") == ["\u{FEFF}a.md"])
        #expect(try loaded.uri(of: "\u{FEFF}a.md") == "skill://pdf/%EF%BB%BFa.md")
        #expect(try await loaded.read(path: "\u{FEFF}a.md") == data("bom"))
        #expect(try await loaded.read(path: "a.md") == data("plain"))

        do {
            _ = try loaded.contents(ofDirectory: "a\nb")
            Issue.record("listed control-char directory path")
        } catch let error as SkillVerificationError {
            #expect(error.reason == .unlistedFile)
            #expect(!error.message.contains("\n"))
        }
    }

    @Test("contents(ofDirectory:) returns SkillDirectoryContents with files and directories")
    func directoryContentsStruct() async throws {
        let package = try SkillPackage(
            path: "pdf",
            files: [
                "SKILL.md": pdfManifest,
                "references/FORMS.md": data("forms"),
                "references/nested/DETAIL.md": data("detail"),
                "templates/a.md": data("a"),
            ])
        let (client, server) = try await connect(InMemorySkillCatalog([package]))
        defer { Task { await client.disconnect(); await server.stop() } }
        let loaded = try await client.loadSkill(try #require(try await client.listSkills().skills.first))

        let root: SkillDirectoryContents = try loaded.contents(ofDirectory: "")
        #expect(root.files.map(\.uri) == ["skill://pdf/SKILL.md"])
        #expect(root.directories == ["references", "templates"])

        let references: SkillDirectoryContents = try loaded.contents(ofDirectory: "references")
        #expect(references.files.map(\.uri) == ["skill://pdf/references/FORMS.md"])
        #expect(references.directories == ["nested"])

        let nested: SkillDirectoryContents = try loaded.contents(ofDirectory: "references/nested")
        #expect(nested.files.map(\.uri) == ["skill://pdf/references/nested/DETAIL.md"])
        #expect(nested.directories.isEmpty)
    }

    @Test("Server.Capabilities.skills round-trips through extensions[ExtensionID.skills]")
    func capabilitiesSkillsAccessor() throws {
        var capabilities = Server.Capabilities()
        #expect(capabilities.skills == nil)
        #expect(capabilities.extensions == nil)

        capabilities.skills = SkillsExtensionSettings(directoryRead: true)
        #expect(capabilities.skills == SkillsExtensionSettings(directoryRead: true))
        #expect(capabilities.extensions == [ExtensionID.skills: ["directoryRead": true]])

        let encoded = try JSONEncoder().encode(capabilities)
        let decoded = try JSONDecoder().decode(Server.Capabilities.self, from: encoded)
        #expect(decoded == capabilities)
        #expect(decoded.skills == SkillsExtensionSettings(directoryRead: true))

        // Clearing skills when it is the only extension clears extensions to nil.
        capabilities.skills = nil
        #expect(capabilities.skills == nil)
        #expect(capabilities.extensions == nil)

        // Preserves sibling extensions when setting and clearing skills.
        capabilities.extensions = [ExtensionID.tasks: [:]]
        capabilities.skills = SkillsExtensionSettings()
        #expect(capabilities.skills == SkillsExtensionSettings())
        #expect(capabilities.extensions == [ExtensionID.tasks: [:], ExtensionID.skills: [:]])

        capabilities.skills = nil
        #expect(capabilities.skills == nil)
        #expect(capabilities.extensions == [ExtensionID.tasks: [:]])
    }

    @Test("Cancelling frontmatter verification or loadSkill propagates CancellationError")
    func cancellationPropagatesCancellationError() async throws {
        let package = try pdfPackage()
        let skill = package.skill
        let document = String(decoding: pdfManifest, as: UTF8.self)

        // 1. Pre-cancelled Client.verifyFrontmatter must rethrow CancellationError
        // instead of falling back or wrapping in SkillVerificationError.
        let verifyTask = Task<Void, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            for acceptsYAML11 in [false, true] {
                do {
                    try await Client.verifyFrontmatter(
                        of: document,
                        against: skill,
                        options: .init(acceptsYAML11Frontmatter: acceptsYAML11)
                    )
                    Issue.record("expected CancellationError (acceptsYAML11=\(acceptsYAML11))")
                } catch is CancellationError {
                    // Expected
                } catch {
                    Issue.record("expected CancellationError, got \(error) (acceptsYAML11=\(acceptsYAML11))")
                }
            }
        }
        await verifyTask.value

        // 2. Primary .core finishes with a mismatch, then task is cancelled before
        // .yaml11 parsing runs inside matchesYAML11(); CancellationError must propagate.
        let yaml11Doc = "---\nname: legacy\nflag: yes\n---\n"
        let yaml11Skill = Skill(
            uri: "skill://legacy/SKILL.md",
            frontmatter: ["name": "legacy", "flag": true],
            resources: .dynamic
        )
        let mismatchSchemas = Locked<[SkillFrontmatter.Schema]>([])
        let yaml11AfterMismatchTask = Task<Void, Never> {
            do {
                try await Client.verifyFrontmatter(
                    of: yaml11Doc,
                    against: yaml11Skill,
                    options: .init(acceptsYAML11Frontmatter: true)
                ) { doc, schema in
                    mismatchSchemas.withLock { $0.append(schema) }
                    let parsed = try await SkillFrontmatter.parse(document: doc, schema: schema)
                    if schema == .core {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return parsed
                }
                Issue.record("expected CancellationError from YAML 1.1 fallback after .core mismatch")
            } catch is CancellationError {
                // Expected
            } catch {
                Issue.record("expected CancellationError after .core mismatch, got \(error)")
            }
        }
        await yaml11AfterMismatchTask.value
        #expect(mismatchSchemas.withLock { $0 } == [.core, .yaml11])

        // 3. Primary .core fails with SkillFrontmatter.Failure, then task is cancelled
        // before .yaml11 parsing runs inside matchesYAML11(); CancellationError must propagate.
        let coreFailureDoc = "---\nname: legacy\ncount: !!float 1\n---\n"
        let coreFailureSkill = Skill(
            uri: "skill://legacy/SKILL.md",
            frontmatter: ["name": "legacy", "count": 1.0],
            resources: .dynamic
        )
        let failureSchemas = Locked<[SkillFrontmatter.Schema]>([])
        let yaml11AfterFailureTask = Task<Void, Never> {
            do {
                try await Client.verifyFrontmatter(
                    of: coreFailureDoc,
                    against: coreFailureSkill,
                    options: .init(acceptsYAML11Frontmatter: true)
                ) { doc, schema in
                    failureSchemas.withLock { $0.append(schema) }
                    do {
                        return try await SkillFrontmatter.parse(document: doc, schema: schema)
                    } catch let failure as SkillFrontmatter.Failure where schema == .core {
                        withUnsafeCurrentTask { $0?.cancel() }
                        throw failure
                    }
                }
                Issue.record("expected CancellationError from YAML 1.1 fallback after .core failure")
            } catch is CancellationError {
                // Expected
            } catch {
                Issue.record("expected CancellationError after .core failure, got \(error)")
            }
        }
        await yaml11AfterFailureTask.value
        #expect(failureSchemas.withLock { $0 } == [.core, .yaml11])

        // 4. End-to-end loadSkill: let readResource serve SKILL.md completely, hold
        // verifyFrontmatter queued on a dedicated worker pool, then cancel the task
        // to prove CancellationError propagates out of Client.verifyFrontmatter.
        let catalog = AlteredCatalog(base: InMemorySkillCatalog([package]), alter: { $0 })
        let (client, server) = try await connect(catalog)
        defer { Task { await client.disconnect(); await server.stop() } }
        let listedSkill = try #require(try await client.listSkills().skills.first)

        let frontmatterPool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
        defer { frontmatterPool.shutdown() }
        let gate = WorkerGate()
        defer { gate.release() }

        let blockerTask = Task {
            try await frontmatterPool.run {
                gate.markStartedAndWait()
                return true
            }
        }
        #expect(await eventually { gate.didStart })

        let loadTask = Task<LoadedSkill, any Error> {
            try await client.loadSkill(
                listedSkill,
                options: .init(acceptsYAML11Frontmatter: true),
                frontmatterPool: frontmatterPool
            )
        }

        // Wait until readResource has served SKILL.md and loadSkill has entered
        // Client.verifyFrontmatter and queued its parse job on frontmatterPool.
        #expect(await eventually { frontmatterPool.queuedCount == 1 })
        #expect(await catalog.recorder.reads == ["skill://pdf/SKILL.md"])

        loadTask.cancel()
        do {
            _ = try await loadTask.value
            Issue.record("expected CancellationError from loadSkill")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("expected CancellationError from loadSkill, got \(error)")
        }

        gate.release()
        #expect(try await blockerTask.value == true)
    }

    @Test("Nested skills load cleanly via Client.loadSkill regardless of catalog order or add(_:) updates")
    func nestedSkillLoadVerification() async throws {
        let parentManifest = data("---\nname: acme\ndescription: Parent skill\n---\n\nParent body\n")
        let staleChildManifest = data("---\nname: billing\ndescription: Stale child\n---\n\nOld\n")
        let freshChildManifest = data("---\nname: billing\ndescription: Fresh child\n---\n\nNew\n")
        let updatedChildManifest = data("---\nname: billing\ndescription: Updated child\n---\n\nUpdated v2\n")

        let parent = try SkillPackage(
            path: "acme",
            files: [
                "SKILL.md": parentManifest,
                "billing/SKILL.md": staleChildManifest,
                "billing/guide.md": data("old-guide"),
                "billing/parent-only.md": data("parent-only"),
            ]
        )
        let child = try SkillPackage(
            path: "acme/billing",
            files: [
                "SKILL.md": freshChildManifest,
                "guide.md": data("new-guide"),
            ]
        )
        let updatedChild = try SkillPackage(
            path: "acme/billing",
            files: [
                "SKILL.md": updatedChildManifest,
                "guide.md": data("updated-guide-v2"),
            ]
        )

        for order in [[parent, child], [child, parent]] {
            let catalog = InMemorySkillCatalog(order)
            let (client, server) = try await connect(catalog)
            do {
                let loaded = try await client.loadSkill(uri: "skill://acme/billing/SKILL.md")
                #expect(loaded.content == String(decoding: freshChildManifest, as: UTF8.self))
                #expect(try await loaded.read(path: "guide.md") == data("new-guide"))

                // Enclosing skill still loads and serves non-overlapping files, while reading
                // a path overlapped by the nested skill fails verification because resources/read
                // serves the deeper package's bytes.
                let parentLoaded = try await client.loadSkill(uri: "skill://acme/SKILL.md")
                #expect(parentLoaded.content == String(decoding: parentManifest, as: UTF8.self))
                #expect(try await parentLoaded.read(path: "billing/parent-only.md") == data("parent-only"))
                do {
                    _ = try await parentLoaded.read(path: "billing/guide.md")
                    Issue.record("expected SkillVerificationError for overlapped parent file")
                } catch let error as SkillVerificationError {
                    #expect(error.reason == .digestMismatch)
                }

                await catalog.add(updatedChild)
                let reloaded = try await client.loadSkill(uri: "skill://acme/billing/SKILL.md")
                #expect(reloaded.content == String(decoding: updatedChildManifest, as: UTF8.self))
                #expect(try await reloaded.read(path: "guide.md") == data("updated-guide-v2"))
            } catch {
                await client.disconnect()
                await server.stop()
                throw error
            }
            await client.disconnect()
            await server.stop()
        }
    }
}
