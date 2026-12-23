import Foundation
import Testing

@testable import MCP

// Skills on the server (SEP-2640): packages, the in-memory catalog, and the
// wire at 2026-07-28 and through `initialize`.

private func data(_ text: String) -> Data { Data(text.utf8) }

private func manifest(_ name: String, _ description: String = "Does things", extra: String = "") -> Data {
    data("---\nname: \(name)\ndescription: \(description)\n\(extra)---\n\n# \(name)\n")
}

private func package(_ path: String, _ files: [String: Data] = [:]) throws -> SkillPackage {
    let name = String(path.split(separator: "/").last!)
    return try SkillPackage(path: path, files: files.merging(["SKILL.md": manifest(name)]) { file, _ in file })
}

private func statelessMessage(id: Int, method: String, params: [String: Value] = [:]) -> String {
    var params = params
    params["_meta"] = [
        MetaKey.protocolVersion: .string(Version.v2026_07_28), MetaKey.clientCapabilities: [:],
    ]
    let value: Value = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)]
    return String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
}

@Suite("Skill packages")
struct SkillPackageTests {
    @Test("The entry: SKILL.md first, digests and sizes of the bytes, verbatim frontmatter")
    func entry() throws {
        let skill = try SkillPackage(
            path: "acme/billing/refunds",
            files: [
                "SKILL.md": manifest("refunds", extra: "metadata:\n  version: \"2.1\"\n"),
                "examples/email.md": data("hi"),
                "a file.txt": data(""),
            ]
        ).skill
        #expect(skill.uri == "skill://acme/billing/refunds/SKILL.md")
        #expect(skill.rootURI == "skill://acme/billing/refunds")
        #expect(skill.frontmatter == ["name": "refunds", "description": "Does things", "metadata": ["version": "2.1"]])
        guard case .manifest(let files) = skill.resources else { Issue.record("no manifest"); return }
        #expect(
            files.map(\.uri) == [
                "skill://acme/billing/refunds/SKILL.md", "skill://acme/billing/refunds/a%20file.txt",
                "skill://acme/billing/refunds/examples/email.md",
            ])
        #expect(files[2].digest == "sha256:8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4")
        #expect(files[2].size == 2)
        #expect(files[1].digest == "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(skill.manifestResource.name == "refunds")
        #expect(skill.manifestResource.mimeType == "text/markdown")
    }

    @Test(
        "Invalid skills are refused",
        arguments: [
            ("pdf", ["README.md": data("x")]),
            ("pdf", ["SKILL.md": data("# no frontmatter")]),
            ("pdf", ["SKILL.md": data("---\nname: pdf\n---\n")]),
            ("pdf", ["SKILL.md": data("---\nname: other\ndescription: d\n---\n")]),
            ("Pdf", ["SKILL.md": manifest("Pdf")]),
            ("a--b", ["SKILL.md": manifest("a--b")]),
            ("-a", ["SKILL.md": manifest("-a")]),
            ("x/../pdf", ["SKILL.md": manifest("pdf")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "../escape": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a//b": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a\\b": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a\\\u{0301}b": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a\u{0}b": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a\nb": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "Icon\r": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a\tb": data("x")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a\u{7F}b": data("x")]),
            ("pdf", ["SKILL.md": Data([0xFF, 0xFE])]),
            ("pdf", ["SKILL.md": data("---\nname: pdf\ndescription: d\nx: .inf\n---\n")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "a": data("x"), "a/b": data("y")]),
            ("pdf", ["SKILL.md": manifest("pdf"), "SKILL.md/x": data("x")]),
        ] as [(String, [String: Data])])
    func invalid(_ path: String, _ files: [String: Data]) {
        #expect(throws: SkillPackage.ValidationError.self) { try SkillPackage(path: path, files: files) }
    }

    @Test("Limits: 512 files and 16 MiB, unless not enforced; a valid scheme")
    func limits() throws {
        var files = (0..<512).reduce(into: [String: Data]()) { $0["f\($1).txt"] = Data() }
        files["SKILL.md"] = manifest("big")
        #expect(throws: SkillPackage.ValidationError.self) { try SkillPackage(path: "big", files: files) }
        _ = try SkillPackage(path: "big", files: files, enforcesLimits: false)
        let large = ["SKILL.md": manifest("large"), "blob": Data(count: Skill.maximumTotalByteCount)]
        #expect(throws: SkillPackage.ValidationError.self) { try SkillPackage(path: "large", files: large) }
        #expect(throws: SkillPackage.ValidationError.self) {
            try SkillPackage(path: "pdf", files: ["SKILL.md": manifest("pdf")], scheme: "Not A Scheme")
        }
        let github = try SkillPackage(path: "owner/repo/pdf", files: ["SKILL.md": manifest("pdf")], scheme: "github")
        #expect(github.skill.uri == "github://owner/repo/pdf/SKILL.md")
    }

    @Test("A directory over the limits is refused before its files are read")
    func directoryLimits() throws {
        let skill = FileManager.default.temporaryDirectory.appendingPathComponent("large-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: skill) }
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try manifest("large").write(to: skill.appendingPathComponent("SKILL.md"))
        // A sparse file over 16 MiB that cannot be read: reading it would
        // throw a file error instead of the limit.
        let blob = skill.appendingPathComponent("blob")
        #expect(FileManager.default.createFile(atPath: blob.path, contents: nil))
        let handle = try FileHandle(forWritingTo: blob)
        try handle.truncate(atOffset: UInt64(Skill.maximumTotalByteCount) + 1)
        try handle.close()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blob.path)

        #expect(throws: SkillPackage.ValidationError.self) { try SkillPackage(path: "large", directory: skill) }
    }

    @Test("A directory: files below it, without dotfiles or links that leave it")
    func directory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skill-\(UUID().uuidString)")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let skill = root.appendingPathComponent("pdf")
        try FileManager.default.createDirectory(
            at: skill.appendingPathComponent("references"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skill.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try manifest("pdf").write(to: skill.appendingPathComponent("SKILL.md"))
        try data("forms").write(to: skill.appendingPathComponent("references/FORMS.md"))
        try data("x").write(to: skill.appendingPathComponent(".DS_Store"))
        try data("x").write(to: skill.appendingPathComponent(".git/HEAD"))
        try data("secret").write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: skill.appendingPathComponent("leak.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: skill.appendingPathComponent("leakdir"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: skill.appendingPathComponent("forms.md"),
            withDestinationURL: skill.appendingPathComponent("references/FORMS.md"))

        let package = try SkillPackage(path: "pdf", directory: skill)
        #expect(package.files.keys.sorted() == ["SKILL.md", "forms.md", "references/FORMS.md"])
    }

    // NTFS refuses control characters in file names, so the test cannot make its files.
    #if !os(Windows)
        @Test("A directory skips files and directories whose names contain ASCII control characters")
        func directorySkipsControlCharacterNames() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("skill-ctrl-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let skillDir = root.appendingPathComponent("pdf")
            try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: skillDir.appendingPathComponent("bad\ndir"), withIntermediateDirectories: true)
            try manifest("pdf").write(to: skillDir.appendingPathComponent("SKILL.md"))
            try data("ok").write(to: skillDir.appendingPathComponent("guide.md"))
            try data("icon").write(to: skillDir.appendingPathComponent("Icon\r"))
            try data("skip").write(to: skillDir.appendingPathComponent("bad\ndir/inside.md"))
            try data("dot").write(to: skillDir.appendingPathComponent(".\u{0301}env"))
            try FileManager.default.createSymbolicLink(
                atPath: skillDir.appendingPathComponent("icon-link.md").path,
                withDestinationPath: "Icon\r")
            try FileManager.default.createSymbolicLink(
                atPath: skillDir.appendingPathComponent("dot-link.md").path,
                withDestinationPath: ".\u{0301}env")

            let built = try SkillPackage(path: "pdf", directory: skillDir)
            #expect(built.files.keys.sorted() == ["SKILL.md", "guide.md"])

            // Confirm the built package loads cleanly through the SDK client.
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init()))
            await server.serveSkills([built])
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            try await server.start(transport: serverTransport)
            let client = Client(info: .init(name: "c", version: "1"))
            try await client.connect(transport: clientTransport)
            defer { Task { await client.disconnect(); await server.stop() } }

            let loaded = try await client.loadSkill(uri: "skill://pdf/SKILL.md")
            #expect(try await loaded.read(path: "guide.md") == data("ok"))
        }
    #endif

    @Test("A directory uses UTF-8 byte root confinement for combining-mark root files and non-ASCII roots")
    func directoryUTF8RootConfinement() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("skill-utf8-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let skillDir = base.appendingPathComponent("caf\u{00E9}")
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try manifest("pdf").write(to: skillDir.appendingPathComponent("SKILL.md"))
        try data("combining").write(to: skillDir.appendingPathComponent("\u{0301}README"))
        try FileManager.default.createSymbolicLink(
            atPath: skillDir.appendingPathComponent("link.md").path,
            withDestinationPath: "\u{0301}README")

        let built = try SkillPackage(path: "pdf", directory: skillDir)
        #expect(built.files.keys.sorted() == ["SKILL.md", "link.md", "\u{0301}README"])
        #expect(built.files["\u{0301}README"] == data("combining"))
        #expect(built.files["link.md"] == data("combining"))

        // If the filesystem supports distinct NFC and NFD sibling directories (e.g. Linux ext4),
        // a symlink from the NFC skill root into its NFD sibling must still be excluded.
        let nfdSibling = base.appendingPathComponent("cafe\u{0301}")
        if !FileManager.default.fileExists(atPath: nfdSibling.path) {
            try FileManager.default.createDirectory(at: nfdSibling, withIntermediateDirectories: true)
            let secret = nfdSibling.appendingPathComponent("secret.txt")
            try data("secret").write(to: secret)
            try FileManager.default.createSymbolicLink(
                at: skillDir.appendingPathComponent("escape.txt"),
                withDestinationURL: secret)
            let checked = try SkillPackage(path: "pdf", directory: skillDir)
            #expect(checked.files["escape.txt"] == nil)
        }
    }

    @Test("A directory: links to dotfiles inside it are skipped as the dotfiles are")
    func hiddenLinks() async throws {
        // A hidden directory above the skill hides nothing in it.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(".skills-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let skill = root.appendingPathComponent("pdf")
        let manager = FileManager.default
        try manager.createDirectory(at: skill.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try manager.createDirectory(at: skill.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try manifest("pdf").write(to: skill.appendingPathComponent("SKILL.md"))
        try data("TOKEN=x").write(to: skill.appendingPathComponent(".env"))
        try data("[core]").write(to: skill.appendingPathComponent(".git/config"))
        try data("guide").write(to: skill.appendingPathComponent("docs/guide.md"))
        for (name, target) in [
            ("env", ".env"), ("cfg", ".git/config"), ("git", ".git"), ("docs/env", "../.env"),
            ("guide.md", "docs/guide.md"),
        ] {
            try manager.createSymbolicLink(atPath: skill.appendingPathComponent(name).path, withDestinationPath: target)
        }

        let package = try SkillPackage(path: "pdf", directory: skill)
        #expect(package.files.keys.sorted() == ["SKILL.md", "docs/guide.md", "guide.md"])
        guard case .manifest(let files) = package.skill.resources else { Issue.record("no manifest"); return }
        #expect(files.map(\.uri) == ["skill://pdf/SKILL.md", "skill://pdf/docs/guide.md", "skill://pdf/guide.md"])
        let catalog = InMemorySkillCatalog([package])
        let readContext = Server.HandlerContext(requestID: 1, method: ReadResource.name)
        for uri in ["skill://pdf/env", "skill://pdf/cfg", "skill://pdf/git/config", "skill://pdf/docs/env"] {
            #expect(await catalog.readResource(uri: uri, context: readContext) == nil, "\(uri)")
        }
    }

    @Test("A file is found by its URI segment by segment; an encoded / names no file")
    func fileAtURI() async throws {
        let catalog = InMemorySkillCatalog([
            try package("pdf", ["references/FORMS.md": data("forms"), "a b/c%.md": data("c")]),
        ])
        let readContext = Server.HandlerContext(requestID: 1, method: ReadResource.name)
        #expect(await catalog.readResource(uri: "skill://pdf/references/FORMS.md", context: readContext)?.contents.first?.body == .text("forms"))
        #expect(await catalog.readResource(uri: "skill://pdf/%72eferences/FORMS.md", context: readContext)?.contents.first?.body == .text("forms"))
        #expect(await catalog.readResource(uri: "skill://pdf/a%20b/c%25.md", context: readContext)?.contents.first?.body == .text("c"))
        for uri in [
            "skill://pdf/references%2FFORMS.md", "skill://pdf/references%2fFORMS.md", "skill://pdf/references//FORMS.md",
            "skill://pdf//references/FORMS.md", "skill://pdf/references/FORMS.md/", "skill://pdf/a%20b%2Fc%25.md",
            "skill://pdf/references/%E0.md", "skill://pdf/references/FORMS.md\n", "skill://pdf/references/FORMS%0A.md",
            "skill://pdf/references/%00FORMS.md",
        ] {
            #expect(await catalog.readResource(uri: uri, context: readContext) == nil, "\(uri)")
        }
    }

    @Test("Contents: UTF-8 text as text, other bytes and binary types as blobs")
    func contents() async throws {
        let text = SkillPackage.contents(data("é"), uri: "u", mimeType: "text/markdown")
        #expect(text.body == .text("é"))
        let invalid = SkillPackage.contents(Data([0xC3]), uri: "u", mimeType: "text/plain")
        #expect(invalid.body == .blob(Data([0xC3])))
        #expect(try wireString(invalid).contains(#""blob":"ww==""#))
        let image = SkillPackage.contents(data("png"), uri: "u", mimeType: "image/png")
        #expect(image.body == .blob(data("png")))
        #expect(SkillPackage.mimeType(of: "scripts/extract.py") == "text/x-python")
        #expect(SkillPackage.mimeType(of: "templates/a.MD") == "text/markdown")
        #expect(SkillPackage.mimeType(of: "LICENSE") == "text/plain")
        #expect(SkillPackage.mimeType(of: "archive.bin") == "application/octet-stream")
        #expect(SkillPackage.mimeType(of: "dir.v1/\u{0301}README") == "text/plain")
        #expect(SkillPackage.mimeType(of: "dir.v1/\u{0301}doc.md") == "text/markdown")
        #expect(SkillPackage.mimeType(of: "foo.\u{0301}md") == "application/octet-stream")
        let catalog = InMemorySkillCatalog([try package("pdf", ["dir.v1/\u{0301}README": data("hello")])])
        let readContext = Server.HandlerContext(requestID: 1, method: ReadResource.name)
        let served = try #require(
            await catalog.readResource(uri: "skill://pdf/dir.v1/%CC%81README", context: readContext)?.contents.first)
        #expect(served.mimeType == "text/plain")
        #expect(served.body == .text("hello"))
    }
}

@Suite("In-memory skill catalog")
struct InMemorySkillCatalogTests {
    private let listContext = Server.HandlerContext(requestID: 1, method: ListSkills.name)
    private let getContext = Server.HandlerContext(requestID: 1, method: GetSkill.name)
    private let readContext = Server.HandlerContext(requestID: 1, method: ReadResource.name)
    private let dirContext = Server.HandlerContext(requestID: 1, method: ReadResourceDirectory.name)

    @Test("Pages of the listing, an invalid cursor, replacing the skills")
    func listing() async throws {
        let catalog = InMemorySkillCatalog(try ["a", "b", "c"].map { try package($0) }, pageSize: 2)
        let first = try await catalog.listSkills(cursor: nil, context: listContext)
        #expect(first.skills.map(\.name) == ["a", "b"])
        let second = try await catalog.listSkills(cursor: try #require(first.nextCursor), context: listContext)
        #expect(second.skills.map(\.name) == ["c"])
        #expect(second.nextCursor == nil)
        await #expect(throws: MCPError.invalidParams("Invalid cursor")) {
            try await catalog.listSkills(cursor: "x", context: listContext)
        }

        await catalog.replaceSkills(with: [try package("a"), try package("d"), try package("a", ["new.md": data("n")])])
        #expect(try await catalog.listSkills(cursor: nil, context: listContext).skills.map(\.name) == ["d", "a"])
        #expect(await catalog.readResource(uri: "skill://a/new.md", context: readContext) != nil)
    }

    @Test("A cursor past the end is -32602; at the end, an empty page")
    func cursorBounds() async throws {
        let catalog = InMemorySkillCatalog(try ["a", "b", "c"].map { try package($0) }, pageSize: 2)
        for cursor in ["4", "1000", String(Int.max)] {
            await #expect(throws: MCPError.invalidParams("Invalid cursor"), "\(cursor)") {
                try await catalog.listSkills(cursor: cursor, context: listContext)
            }
            await #expect(throws: MCPError.invalidParams("Invalid cursor"), "\(cursor)") {
                try await catalog.readDirectory(uri: "skill://a", cursor: cursor, context: dirContext)
            }
        }
        let end = try await catalog.listSkills(cursor: "3", context: listContext)
        #expect(end.skills.isEmpty)
        #expect(end.nextCursor == nil)
        let last = try await catalog.listSkills(cursor: "2", context: listContext)
        #expect(last.skills.map(\.name) == ["c"])
        #expect(try await catalog.readDirectory(uri: "skill://a", cursor: "1", context: dirContext)?.resources.isEmpty == true)

        let unbounded = InMemorySkillCatalog(try ["a", "b", "c"].map { try package($0) }, pageSize: .max)
        #expect(try await unbounded.listSkills(cursor: "1", context: listContext).skills.map(\.name) == ["b", "c"])
        #expect(try await unbounded.readDirectory(uri: "skill://a", cursor: "0", context: dirContext)?.resources.count == 1)
    }

    @Test("Packages with one skill URI: the last wins, its entry, bytes and directories")
    func duplicates() async throws {
        let first = try package("a", ["x.md": data("one"), "old.md": data("o")])
        let second = try package("a", ["x.md": data("two")])
        let replaced = InMemorySkillCatalog()
        await replaced.replaceSkills(with: [first, second])
        for catalog in [InMemorySkillCatalog([first, second]), replaced] {
            #expect(await catalog.skills.count == 1)
            let entry = try #require(await catalog.skill(uri: "skill://a/SKILL.md", context: getContext))
            guard case .manifest(let files) = entry.resources else { Issue.record("no manifest"); return }
            let x = try #require(files.first { $0.uri == "skill://a/x.md" })
            let read = try #require(await catalog.readResource(uri: "skill://a/x.md", context: readContext))
            #expect(read.contents.first?.body == .text("two"))
            #expect(x.digest == SkillResource.digest(of: data("two")))
            let root = try await catalog.readDirectory(uri: "skill://a", cursor: nil, context: dirContext)
            #expect(root?.resources.map(\.name) == ["SKILL.md", "x.md"])
        }
    }

    @Test("Files and directories, prefixes included")
    func directories() async throws {
        let catalog = InMemorySkillCatalog([
            try package("pdf", ["templates/invoice.md": data("i"), "templates/regional/eu.md": data("e")]),
            try package("acme/billing/refunds"),
        ])
        #expect(await catalog.skill(uri: "skill://pdf/SKILL.md", context: getContext)?.name == "pdf")
        #expect(await catalog.skill(uri: "skill://pdf/templates/invoice.md", context: getContext) == nil)
        let read = try #require(await catalog.readResource(uri: "skill://pdf/templates/invoice.md", context: readContext))
        #expect(read.contents.first?.body == .text("i"))
        #expect(read.contents.first?.mimeType == "text/markdown")
        #expect(await catalog.readResource(uri: "skill://pdf/missing.md", context: readContext) == nil)

        let root = try #require(try await catalog.readDirectory(uri: "skill://pdf", cursor: nil, context: dirContext))
        #expect(root.resources.map(\.name) == ["SKILL.md", "templates"])
        #expect(root.resources.last?.mimeType == ReadResourceDirectory.directoryMIMEType)
        let templates = try #require(
            try await catalog.readDirectory(uri: "skill://pdf/templates", cursor: nil, context: dirContext))
        #expect(templates.resources.map(\.uri) == ["skill://pdf/templates/invoice.md", "skill://pdf/templates/regional"])
        #expect(templates.resources.first?.size == 1)
        let prefix = try #require(try await catalog.readDirectory(uri: "skill://acme", cursor: nil, context: dirContext))
        #expect(prefix.resources.map(\.uri) == ["skill://acme/billing"])
        #expect(try await catalog.readDirectory(uri: "skill://pdf/SKILL.md", cursor: nil, context: dirContext) == nil)
        #expect(try await catalog.readDirectory(uri: "skill://pdf/", cursor: nil, context: dirContext) == nil)
    }

    @Test("Incremental add appends, replaces in place preserving order, and updates directories")
    func incrementalAdd() async throws {
        let catalog = InMemorySkillCatalog([
            try package("alpha", ["old.md": data("v1")]),
            try package("beta"),
        ])

        // Appends a new skill at the end
        await catalog.add(try package("acme/billing/gamma", ["refs/guide.md": data("g")]))
        #expect(await catalog.skills.map(\.skill.name) == ["alpha", "beta", "gamma"])
        #expect(try await catalog.readDirectory(uri: "skill://acme", cursor: nil, context: dirContext)?.resources.map(\.name) == ["billing"])
        #expect(
            try await catalog.readDirectory(uri: "skill://acme/billing/gamma/refs", cursor: nil, context: dirContext)?
                .resources.map(\.name) == ["guide.md"]
        )

        // Replaces same URI in place preserving listing order and refreshing files/directories
        await catalog.add(try package("alpha", ["new.md": data("v2")]))
        #expect(await catalog.skills.map(\.skill.name) == ["alpha", "beta", "gamma"])
        #expect(await catalog.readResource(uri: "skill://alpha/old.md", context: readContext) == nil)
        let newFile = try #require(await catalog.readResource(uri: "skill://alpha/new.md", context: readContext))
        #expect(newFile.contents.first?.body == .text("v2"))
        let alphaDir = try #require(try await catalog.readDirectory(uri: "skill://alpha", cursor: nil, context: dirContext))
        #expect(alphaDir.resources.map(\.name) == ["SKILL.md", "new.md"])
    }

    @Test("Incremental remove returns whether removed and prunes orphaned directories")
    func incrementalRemove() async throws {
        let catalog = InMemorySkillCatalog([
            try package("acme/billing/refunds", ["examples/email.md": data("e")]),
            try package("acme/support/triage"),
        ])

        // Removing a missing URI returns false and leaves catalog untouched
        #expect(await catalog.remove(uri: "skill://nope/SKILL.md") == false)
        #expect(await catalog.skills.count == 2)

        // Removing one skill under shared prefix removes its own directories but keeps shared prefix
        #expect(await catalog.remove(uri: "skill://acme/billing/refunds/SKILL.md") == true)
        #expect(await catalog.skills.map(\.skill.name) == ["triage"])
        #expect(await catalog.skill(uri: "skill://acme/billing/refunds/SKILL.md", context: getContext) == nil)
        #expect(await catalog.readResource(uri: "skill://acme/billing/refunds/examples/email.md", context: readContext) == nil)
        #expect(try await catalog.readDirectory(uri: "skill://acme/billing/refunds", cursor: nil, context: dirContext) == nil)
        #expect(try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext) == nil)
        let shared = try #require(try await catalog.readDirectory(uri: "skill://acme", cursor: nil, context: dirContext))
        #expect(shared.resources.map(\.uri) == ["skill://acme/support"])

        // Removing the last skill under the prefix prunes the prefix too
        #expect(await catalog.remove(uri: "skill://acme/support/triage/SKILL.md") == true)
        #expect(await catalog.skills.isEmpty)
        #expect(try await catalog.readDirectory(uri: "skill://acme", cursor: nil, context: dirContext) == nil)
        // Second removal returns false
        #expect(await catalog.remove(uri: "skill://acme/support/triage/SKILL.md") == false)
    }

    @Test("Nested skills resolve files and directories by longest matching root regardless of listing order")
    func nestedSkillPrecedence() async throws {
        let staleChildManifest = manifest("billing", "Stale billing from parent")
        let freshChildManifest = manifest("billing", "Fresh billing from child package")
        let staleGrandchildManifest = manifest("refunds", "Stale refunds from parent")
        let midGrandchildManifest = manifest("refunds", "Stale refunds from billing")
        let freshGrandchildManifest = manifest("refunds", "Fresh refunds from grandchild package")

        let parent = try package(
            "acme",
            [
                "billing/SKILL.md": staleChildManifest,
                "billing/guide.md": data("parent-guide"),
                "billing/parent-only.md": data("only-in-parent"),
                "billing/refunds/SKILL.md": staleGrandchildManifest,
            ]
        )
        let child = try package(
            "acme/billing",
            [
                "SKILL.md": freshChildManifest,
                "guide.md": data("child-guide-v2"),
                "refunds/SKILL.md": midGrandchildManifest,
            ]
        )
        let grandchild = try package(
            "acme/billing/refunds",
            [
                "SKILL.md": freshGrandchildManifest,
                "examples/email.md": data("refund-email"),
            ]
        )

        let orders: [[SkillPackage]] = [
            [parent, child, grandchild],
            [grandchild, child, parent],
            [child, parent, grandchild],
        ]

        for order in orders {
            let replaced = InMemorySkillCatalog()
            await replaced.replaceSkills(with: order)

            for catalog in [InMemorySkillCatalog(order), replaced] {
                // Listing order is preserved untouched.
                #expect(await catalog.skills.map(\.path) == order.map(\.path))

                // skills/get, resources/read, and resources/directory/read agree on the deepest package.
                let billingSkill = try #require(
                    await catalog.skill(uri: "skill://acme/billing/SKILL.md", context: getContext)
                )
                #expect(billingSkill.description == "Fresh billing from child package")

                let billingManifestRead = try #require(
                    await catalog.readResource(uri: "skill://acme/billing/SKILL.md", context: readContext)
                )
                #expect(billingManifestRead.contents.first?.body == .text(String(decoding: freshChildManifest, as: UTF8.self)))

                let billingGuideRead = try #require(
                    await catalog.readResource(uri: "skill://acme/billing/guide.md", context: readContext)
                )
                #expect(billingGuideRead.contents.first?.body == .text("child-guide-v2"))

                let refundsManifestRead = try #require(
                    await catalog.readResource(uri: "skill://acme/billing/refunds/SKILL.md", context: readContext)
                )
                #expect(
                    refundsManifestRead.contents.first?.body
                        == .text(String(decoding: freshGrandchildManifest, as: UTF8.self))
                )

                // Files present only in the enclosing package remain accessible.
                let parentOnlyRead = try #require(
                    await catalog.readResource(uri: "skill://acme/billing/parent-only.md", context: readContext)
                )
                #expect(parentOnlyRead.contents.first?.body == .text("only-in-parent"))

                // Non-canonical percent-encoding inside the nested skill's relative path resolves to the child,
                // while percent-encoding the nested skill's root segment must not leak the parent's stale copy.
                let encodedChildRead = try #require(
                    await catalog.readResource(uri: "skill://acme/billing/%53KILL.md", context: readContext)
                )
                #expect(encodedChildRead.contents.first?.uri == "skill://acme/billing/%53KILL.md")
                #expect(encodedChildRead.contents.first?.body == .text(String(decoding: freshChildManifest, as: UTF8.self)))
                #expect(await catalog.readResource(uri: "skill://acme/%62illing/SKILL.md", context: readContext) == nil)
                for encodedSlash in [
                    "skill://acme/billing/refunds%2FSKILL.md",
                    "skill://acme/billing/refunds/examples%2Femail.md",
                    "skill://acme/billing%2Fguide.md",
                    "skill://acme/billing%2fparent-only.md",
                ] {
                    #expect(await catalog.readResource(uri: encodedSlash, context: readContext) == nil, "\(encodedSlash)")
                }

                let parentOnlyEncoded = try #require(
                    await catalog.readResource(uri: "skill://acme/%62illing/parent-only.md", context: readContext)
                )
                #expect(parentOnlyEncoded.contents.first?.body == .text("only-in-parent"))

                // Directory metadata matches the winning (deepest) package regardless of listing order.
                let billingDir = try #require(
                    try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext)
                )
                let byName = Dictionary(uniqueKeysWithValues: billingDir.resources.map { ($0.name, $0) })
                #expect(byName["SKILL.md"]?.size == freshChildManifest.count)
                #expect(byName["guide.md"]?.size == data("child-guide-v2").count)
                #expect(byName["parent-only.md"]?.size == data("only-in-parent").count)
                #expect(byName["refunds"]?.mimeType == ReadResourceDirectory.directoryMIMEType)

                let refundsDir = try #require(
                    try await catalog.readDirectory(uri: "skill://acme/billing/refunds", cursor: nil, context: dirContext)
                )
                let refundsByName = Dictionary(uniqueKeysWithValues: refundsDir.resources.map { ($0.name, $0) })
                #expect(refundsByName["SKILL.md"]?.size == freshGrandchildManifest.count)
            }
        }
    }

    @Test("Updating or removing a nested skill via add/remove keeps readResource and directories consistent")
    func nestedSkillAddAndRemove() async throws {
        let staleChildManifest = manifest("billing", "Stale billing in parent")
        let childV1Manifest = manifest("billing", "Child v1")
        let childV2Manifest = manifest("billing", "Child v2 updated manifest content")

        let parent = try package(
            "acme",
            [
                "billing/SKILL.md": staleChildManifest,
                "billing/guide.md": data("parent-stale"),
            ]
        )
        let childV1 = try package(
            "acme/billing",
            [
                "SKILL.md": childV1Manifest,
                "guide.md": data("v1"),
            ]
        )
        let childV2 = try package(
            "acme/billing",
            [
                "SKILL.md": childV2Manifest,
                "guide.md": data("v2-updated-guide"),
            ]
        )

        let catalog = InMemorySkillCatalog([parent, childV1])
        await catalog.add(childV2)

        #expect(await catalog.skills.map(\.path) == ["acme", "acme/billing"])
        let updatedManifest = try #require(
            await catalog.readResource(uri: "skill://acme/billing/SKILL.md", context: readContext)
        )
        #expect(updatedManifest.contents.first?.body == .text(String(decoding: childV2Manifest, as: UTF8.self)))
        let updatedGuide = try #require(
            await catalog.readResource(uri: "skill://acme/billing/guide.md", context: readContext)
        )
        #expect(updatedGuide.contents.first?.body == .text("v2-updated-guide"))

        let billingDirAfterAdd = try #require(
            try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext)
        )
        let afterAddByName = Dictionary(uniqueKeysWithValues: billingDirAfterAdd.resources.map { ($0.name, $0) })
        #expect(afterAddByName["SKILL.md"]?.size == childV2Manifest.count)
        #expect(afterAddByName["guide.md"]?.size == data("v2-updated-guide").count)

        // Removing the nested package falls back to the enclosing package's files and sizes.
        #expect(await catalog.remove(uri: "skill://acme/billing/SKILL.md") == true)
        #expect(await catalog.skill(uri: "skill://acme/billing/SKILL.md", context: getContext) == nil)
        let restoredManifest = try #require(
            await catalog.readResource(uri: "skill://acme/billing/SKILL.md", context: readContext)
        )
        #expect(restoredManifest.contents.first?.body == .text(String(decoding: staleChildManifest, as: UTF8.self)))
        let billingDirAfterRemove = try #require(
            try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext)
        )
        let afterRemoveByName = Dictionary(uniqueKeysWithValues: billingDirAfterRemove.resources.map { ($0.name, $0) })
        #expect(afterRemoveByName["SKILL.md"]?.size == staleChildManifest.count)
    }

    @Test("Nested skill directory/file collisions resolve to the deeper package regardless of order")
    func nestedSkillFileDirectoryCollision() async throws {
        // Parent has a file named `billing`; child has skill root `acme/billing` (a directory).
        let parentWithFile = try package("acme", ["billing": data("parent-file")])
        let childSkill = try package("acme/billing")

        for order in [[parentWithFile, childSkill], [childSkill, parentWithFile]] {
            let catalog = InMemorySkillCatalog(order)
            let acmeDir = try #require(try await catalog.readDirectory(uri: "skill://acme", cursor: nil, context: dirContext))
            let billingEntry = try #require(acmeDir.resources.first { $0.name == "billing" })
            #expect(billingEntry.mimeType == ReadResourceDirectory.directoryMIMEType)
            let billingDir = try #require(
                try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext)
            )
            #expect(billingDir.resources.map(\.name) == ["SKILL.md"])
            #expect(await catalog.readResource(uri: "skill://acme/billing", context: readContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/%62illing", context: readContext) == nil)
        }

        // Parent has a directory tree under `billing/notes` and a same-prefix sibling `billing/notes2`;
        // child has a regular file `notes`.
        let parentWithDir = try package(
            "acme",
            [
                "billing/notes/old.md": data("old"),
                "billing/notes/sub/deep.md": data("deep"),
                "billing/notes2/keep.md": data("keep"),
            ]
        )
        let childWithFile = try package("acme/billing", ["notes": data("summary")])

        for order in [[parentWithDir, childWithFile], [childWithFile, parentWithDir]] {
            let catalog = InMemorySkillCatalog(order)
            let billingDir = try #require(
                try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext)
            )
            let notesEntry = try #require(billingDir.resources.first { $0.name == "notes" })
            #expect(notesEntry.mimeType == "text/plain")
            #expect(notesEntry.size == 7)
            let readNotes = try #require(
                await catalog.readResource(uri: "skill://acme/billing/notes", context: readContext)
            )
            #expect(readNotes.contents.first?.body == .text("summary"))

            // Shadowed directory and its entire descendant subtree are pruned.
            #expect(try await catalog.readDirectory(uri: "skill://acme/billing/notes", cursor: nil, context: dirContext) == nil)
            #expect(
                try await catalog.readDirectory(uri: "skill://acme/billing/notes/sub", cursor: nil, context: dirContext) == nil
            )
            #expect(await catalog.readResource(uri: "skill://acme/billing/notes/old.md", context: readContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/billing/notes/sub/deep.md", context: readContext) == nil)

            // Same-prefix sibling directory is unaffected.
            let notes2Dir = try #require(
                try await catalog.readDirectory(uri: "skill://acme/billing/notes2", cursor: nil, context: dirContext)
            )
            #expect(notes2Dir.resources.map(\.name) == ["keep.md"])
            let keepRead = try #require(
                await catalog.readResource(uri: "skill://acme/billing/notes2/keep.md", context: readContext)
            )
            #expect(keepRead.contents.first?.body == .text("keep"))
        }

        // Three-level re-promotion: grandparent dir -> parent file -> grandchild skill root.
        let grandchildManifest = manifest("sub", "Grandchild sub skill")
        let grandchildSkill = try package("acme/billing/notes/sub", ["SKILL.md": grandchildManifest])
        for order in [
            [parentWithDir, childWithFile, grandchildSkill],
            [grandchildSkill, childWithFile, parentWithDir],
            [childWithFile, grandchildSkill, parentWithDir],
        ] {
            let catalog = InMemorySkillCatalog(order)
            #expect(await catalog.readResource(uri: "skill://acme/billing/notes", context: readContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/billing/notes/old.md", context: readContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/billing/notes/sub/deep.md", context: readContext) == nil)
            let notesDir = try #require(
                try await catalog.readDirectory(uri: "skill://acme/billing/notes", cursor: nil, context: dirContext)
            )
            #expect(notesDir.resources.map(\.name) == ["sub"])
            let subDir = try #require(
                try await catalog.readDirectory(uri: "skill://acme/billing/notes/sub", cursor: nil, context: dirContext)
            )
            #expect(subDir.resources.map(\.name) == ["SKILL.md"])
            let subManifest = try #require(
                await catalog.readResource(uri: "skill://acme/billing/notes/sub/SKILL.md", context: readContext)
            )
            #expect(subManifest.contents.first?.body == .text(String(decoding: grandchildManifest, as: UTF8.self)))
        }
    }

    @Test("Catalog URI lookup enforces exact scalars, strict UTF-8 percent decoding, and scheme isolation")
    func exactScalarsPercentDecodingAndSchemes() async throws {
        // Combining marks after `/` or `\` cannot disguise traversal or backslashes,
        // canonically equivalent `S\u{212A}ILL.md` is not `SKILL.md`, and canonically
        // equivalent file/directory pairs (`K` vs `\u{212A}/child.md`, NFC vs NFD)
        // remain rejected to avoid clashes on normalizing filesystems such as APFS.
        #expect(throws: SkillPackage.ValidationError.self) {
            try SkillPackage(path: "pdf", files: ["SKILL.md": manifest("pdf"), "../\u{0301}escape": data("x")])
        }
        #expect(throws: SkillPackage.ValidationError.self) {
            try SkillPackage(path: "pdf", files: ["S\u{212A}ILL.md": manifest("pdf")])
        }
        #expect(throws: SkillPackage.ValidationError.self) {
            try SkillPackage(path: "pdf", files: ["SKILL.md": manifest("pdf"), "a\\\u{0301}b": data("x")])
        }
        #expect(throws: SkillPackage.ValidationError.self) {
            try SkillPackage(
                path: "pdf",
                files: ["SKILL.md": manifest("pdf"), "K": data("ascii-k"), "\u{212A}/child.md": data("kelvin-dir")]
            )
        }
        #expect(throws: SkillPackage.ValidationError.self) {
            try SkillPackage(
                path: "pdf",
                files: ["SKILL.md": manifest("pdf"), "caf\u{00E9}": data("nfc"), "cafe\u{0301}/x.md": data("nfd")]
            )
        }
        #expect(SkillPackage.mimeType(of: "v1.0/\u{0301}README") == "text/plain")

        let parent = try package(
            "acme",
            [
                "K/file.md": data("ascii-k"),
                "billing/cafe\u{0301}.md": data("nfd-parent"),
                "a/\u{0301}b": data("combining"),
                "\u{FEFF}bom.md": data("bom-bytes"),
                "a b/c%.md": data("encoded-chars"),
            ]
        )
        let child = try package(
            "acme/billing",
            [
                "caf\u{00E9}.md": data("nfc-child"),
            ]
        )
        let githubChild = try SkillPackage(
            path: "acme/billing",
            files: ["SKILL.md": manifest("billing", "GitHub scheme child")],
            scheme: "github"
        )

        for order in [[parent, child, githubChild], [githubChild, child, parent]] {
            let catalog = InMemorySkillCatalog(order)

            // U+212A KELVIN SIGN does not match ASCII `K` anywhere in the catalog.
            #expect(await catalog.readResource(uri: "skill://acme/S\u{212A}ILL.md", context: readContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/S%E2%84%AAILL.md", context: readContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/\u{212A}/file.md", context: readContext) == nil)
            #expect(await catalog.skill(uri: "skill://acme/S\u{212A}ILL.md", context: getContext) == nil)
            #expect(try await catalog.readDirectory(uri: "skill://acme/\u{212A}", cursor: nil, context: dirContext) == nil)

            // NFC and NFD are distinct exact scalar sequences with deterministic directory ordering.
            let nfc = try #require(await catalog.readResource(uri: "skill://acme/billing/caf%C3%A9.md", context: readContext))
            #expect(nfc.contents.first?.body == .text("nfc-child"))
            let nfd = try #require(
                await catalog.readResource(uri: "skill://acme/billing/cafe%CC%81.md", context: readContext)
            )
            #expect(nfd.contents.first?.body == .text("nfd-parent"))
            let childOnlyCatalog = InMemorySkillCatalog([child])
            #expect(await childOnlyCatalog.readResource(uri: "skill://acme/billing/cafe%CC%81.md", context: readContext) == nil)
            #expect(
                await childOnlyCatalog.readResource(uri: "skill://acme/billing/caf%C3%A9.md", context: readContext)?
                    .contents.first?.body == .text("nfc-child")
            )
            let billingDir = try #require(
                try await catalog.readDirectory(uri: "skill://acme/billing", cursor: nil, context: dirContext)
            )
            #expect(
                billingDir.resources.map(\.uri) == [
                    "skill://acme/billing/SKILL.md",
                    "skill://acme/billing/caf%C3%A9.md",
                    "skill://acme/billing/cafe%CC%81.md",
                ]
            )

            // Leading UTF-8 BOM (%EF%BB%BF) is preserved in canonical and lowercase-hex URIs.
            let bomCanonical = try #require(
                await catalog.readResource(uri: "skill://acme/%EF%BB%BFbom.md", context: readContext)
            )
            #expect(bomCanonical.contents.first?.body == .text("bom-bytes"))
            let bomLower = try #require(
                await catalog.readResource(uri: "skill://acme/%ef%bb%bfbom.md", context: readContext)
            )
            #expect(bomLower.contents.first?.body == .text("bom-bytes"))

            // Combining mark after encoded slash `%2F%CC%81` is rejected, while literal `/` before combining mark works.
            #expect(await catalog.readResource(uri: "skill://acme/a%2F%CC%81b", context: readContext) == nil)
            let combiningEncoded = try #require(
                await catalog.readResource(uri: "skill://acme/a/%CC%81b", context: readContext)
            )
            #expect(combiningEncoded.contents.first?.body == .text("combining"))
            let combiningUnencoded = try #require(
                await catalog.readResource(uri: "skill://acme/a/\u{0301}b", context: readContext)
            )
            #expect(combiningUnencoded.contents.first?.body == .text("combining"))

            // Spaces, `%`, and lowercase hex decode cleanly; malformed escapes, empty segments, and other schemes return nil.
            let spaced = try #require(
                await catalog.readResource(uri: "skill://acme/a%20b/c%25.md", context: readContext)
            )
            #expect(spaced.contents.first?.body == .text("encoded-chars"))
            let unencodedSpace = try #require(
                await catalog.readResource(uri: "skill://acme/a b/c%25.md", context: readContext)
            )
            #expect(unencodedSpace.contents.first?.body == .text("encoded-chars"))
            for invalid in [
                "skill://acme/a%20b/c%.md",
                "skill://acme/a%2",
                "skill://acme/%ZZ",
                "skill://acme/%E0.md",
                "skill://acme/%C3%28.md",
                "skill://acme//SKILL.md",
                "skill://acme/K//file.md",
                "skill://acme/SKILL.md/",
                "SKILL://acme/SKILL.md",
                "app://acme/SKILL.md",
                "://acme/SKILL.md",
                "not-a-uri",
            ] {
                #expect(await catalog.readResource(uri: invalid, context: readContext) == nil, "\(invalid)")
            }

            // Distinct URI schemes do not shadow each other.
            let skillScheme = try #require(
                await catalog.readResource(uri: "skill://acme/billing/SKILL.md", context: readContext)
            )
            #expect(skillScheme.contents.first?.body == .text(String(decoding: manifest("billing"), as: UTF8.self)))
            let githubScheme = try #require(
                await catalog.readResource(uri: "github://acme/billing/SKILL.md", context: readContext)
            )
            #expect(
                githubScheme.contents.first?.body
                    == .text(String(decoding: manifest("billing", "GitHub scheme child"), as: UTF8.self))
            )

            // remove(uri:) rejects canonically equivalent U+212A spellings.
            #expect(await catalog.remove(uri: "skill://acme/S\u{212A}ILL.md") == false)
            #expect(await catalog.skills.count == 3)
        }
    }

    @Test("Promoting an enclosing skill manifest URI to a directory reconciles bySkillURI and listSkills")
    func manifestPromotedToDirectory() async throws {
        let enclosing = try package("acme", ["notes.md": data("enclosing-note")])
        let nested = try package("acme/SKILL.md/sub")
        let sibling = try package("other")

        for order in [[enclosing, nested, sibling], [nested, enclosing, sibling], [sibling, nested, enclosing]] {
            let catalog = InMemorySkillCatalog(order, pageSize: 1)

            // All registered packages are retained in `skills`, while shadowed `acme` is omitted from listings and get.
            #expect(await catalog.skills.count == 3)
            #expect(await catalog.skill(uri: "skill://acme/SKILL.md", context: getContext) == nil)
            #expect(await catalog.readResource(uri: "skill://acme/SKILL.md", context: readContext) == nil)
            #expect(
                try await catalog.readDirectory(uri: "skill://acme/SKILL.md", cursor: nil, context: dirContext)?
                    .resources.map(\.name) == ["sub"]
            )
            // Non-overlapping enclosing files remain readable.
            let note = try #require(await catalog.readResource(uri: "skill://acme/notes.md", context: readContext))
            #expect(note.contents.first?.body == .text("enclosing-note"))

            // Paginated skills/list and resources/list omit shadowed `acme` with contiguous cursors.
            var listedURIs: [String] = []
            var cursor: String?
            repeat {
                let page = try await catalog.listSkills(cursor: cursor, context: listContext)
                listedURIs += page.skills.map(\.uri)
                cursor = page.nextCursor
            } while cursor != nil
            let expectedURIs = order
                .filter { $0.skill.uri != "skill://acme/SKILL.md" }
                .map(\.skill.uri)
            #expect(listedURIs == expectedURIs)

            let resourcesPage1 = try await catalog.listResources(cursor: nil, context: listContext)
            #expect(resourcesPage1.resources.map(\.uri) == [expectedURIs[0]])
            let nextResourceCursor = try #require(resourcesPage1.nextCursor)
            let resourcesPage2 = try await catalog.listResources(cursor: nextResourceCursor, context: listContext)
            #expect(resourcesPage2.resources.map(\.uri) == [expectedURIs[1]])
            #expect(resourcesPage2.nextCursor == nil)

            // Cursor bounds follow listedSkills.count (2), not skills.count (3).
            let endPage = try await catalog.listSkills(cursor: "2", context: listContext)
            #expect(endPage.skills.isEmpty)
            #expect(endPage.nextCursor == nil)
            await #expect(throws: MCPError.invalidParams("Invalid cursor")) {
                try await catalog.listSkills(cursor: "3", context: listContext)
            }

            // Removing the shadowing deeper skill restores `acme` cleanly.
            #expect(await catalog.remove(uri: "skill://acme/SKILL.md/sub/SKILL.md") == true)
            #expect(await catalog.skill(uri: "skill://acme/SKILL.md", context: getContext)?.name == "acme")
            #expect(await catalog.readResource(uri: "skill://acme/SKILL.md", context: readContext) != nil)
            #expect(try await catalog.readDirectory(uri: "skill://acme/SKILL.md", cursor: nil, context: dirContext) == nil)
        }
    }

    @Test("readResource bounds canonicalization length while allowing fully percent-encoded file segments")
    func canonicalURILengthBounds() async throws {
        let emptyCatalog = InMemorySkillCatalog()
        #expect(await emptyCatalog.readResource(uri: "skill://a/SKILL.md", context: readContext) == nil)
        #expect(await emptyCatalog.readResource(uri: "skill://a/%53KILL.md", context: readContext) == nil)

        let catalog = InMemorySkillCatalog([try package("a")])

        // Every byte of `SKILL.md` percent-encoded (3x expansion of the file segment) still resolves.
        let fullyEncoded = try #require(
            await catalog.readResource(uri: "skill://a/%53%4B%49%4C%4C%2E%6D%64", context: readContext)
        )
        #expect(fullyEncoded.contents.first?.body == .text(String(decoding: manifest("a"), as: UTF8.self)))

        // Single-segment non-canonical URIs, within-bound empty segments, and oversized URIs return nil cleanly.
        for invalid in [
            "skill://a%20",
            "skill://",
            "skill:///",
            "skill:///%53KILL.md",
            "skill://a//%53KILL.md",
            "skill://a/%53KILL.md/",
            "skill://" + String(repeating: "/", count: 100_000) + "%20",
            "skill://a/" + String(repeating: "x/", count: 10_000) + "%20",
        ] {
            #expect(await catalog.readResource(uri: invalid, context: readContext) == nil)
        }
    }
}

@Suite("Serving skills")
struct SkillServerTests {
    private func server(
        listInResources: Bool = true, appResources: [Resource]? = nil, appPageSize: Int = 1
    ) async throws -> WireExchange {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
        if let appResources {
            await server.setHandler(for: ListResources.self) { params, _ in
                let start = Int(params.cursor ?? "0") ?? 0
                let end = min(appResources.count, start + appPageSize)
                return .init(
                    resources: Array(appResources[start..<end]), nextCursor: end < appResources.count ? "\(end)" : nil)
            }
            await server.setHandler(for: ReadResource.self) { params, _ in
                guard params.uri == "app://doc" else { throw MCPError.resourceNotFound(uri: params.uri) }
                return .init(contents: [.text("doc", uri: params.uri)])
            }
        }
        await server.serveSkills(
            from: InMemorySkillCatalog([
                try package("pdf", ["references/FORMS.md": data("forms")]), try package("acme/refunds"),
            ]),
            listsInResources: listInResources)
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

    @Test("server/discover declares the extension with directoryRead, and resources")
    func discover() async throws {
        let wire = try await server()
        defer { Task { await wire.stop() } }
        let capabilities = try await result(wire, DiscoverServer.name).objectValue?["capabilities"]
        expectWire(
            try #require(capabilities),
            matches: ["extensions": [ExtensionID.skills: ["directoryRead": true]], "resources": [:]])
    }

    @Test("skills/list and skills/get carry resultType and cache hints; an unknown skill is -32602")
    func listAndGet() async throws {
        let wire = try await server()
        defer { Task { await wire.stop() } }
        let listed = try await result(wire, ListSkills.name)
        expectWire(listed, matches: ["resultType": "complete", "ttlMs": "<any>", "cacheScope": "<any>"])
        let skills = try #require(listed.objectValue?["skills"]?.arrayValue)
        #expect(skills.compactMap { $0.objectValue?["uri"]?.stringValue } == [
            "skill://pdf/SKILL.md", "skill://acme/refunds/SKILL.md",
        ])
        let got = try await result(wire, GetSkill.name, ["uri": "skill://pdf/SKILL.md"])
        expectWire(got, matches: ["resultType": "complete", "ttlMs": "<any>", "cacheScope": "<any>"])
        #expect(got.objectValue?["skill"] == skills.first)
        #expect(got.objectValue?["nextCursor"] == nil)
        #expect(try await errorCode(wire, GetSkill.name, ["uri": "skill://nope/SKILL.md"]) == -32602)
        #expect(try await errorCode(wire, GetSkill.name, ["uri": "skill://pdf/references/FORMS.md"]) == -32602)
        for cursor in ["1000", String(Int.max)] {
            #expect(try await errorCode(wire, ListSkills.name, ["cursor": .string(cursor)]) == -32602)
            #expect(
                try await errorCode(wire, ReadResourceDirectory.name, ["uri": "skill://pdf", "cursor": .string(cursor)])
                    == -32602)
        }
    }

    @Test("resources/read: skill files first, then the application's handler")
    func read() async throws {
        let wire = try await server(appResources: [Resource(name: "doc", uri: "app://doc")])
        defer { Task { await wire.stop() } }
        let forms = try await result(wire, ReadResource.name, ["uri": "skill://pdf/references/FORMS.md"])
        expectWire(
            forms,
            matches: [
                "contents": [["uri": "skill://pdf/references/FORMS.md", "mimeType": "text/markdown", "text": "forms"]]
            ])
        let doc = try await result(wire, ReadResource.name, ["uri": "app://doc"])
        expectWire(doc, matches: ["contents": [["text": "doc"]]])
        #expect(try await errorCode(wire, ReadResource.name, ["uri": "skill://pdf/nope.md"]) == -32602)
        // The manifest encodes each component: an encoded / names no file.
        #expect(try await errorCode(wire, ReadResource.name, ["uri": "skill://pdf/references%2FFORMS.md"]) == -32602)
    }

    @Test("Without an application handler, unknown resources are -32602")
    func readWithoutApplication() async throws {
        let wire = try await server()
        defer { Task { await wire.stop() } }
        #expect(try await errorCode(wire, ReadResource.name, ["uri": "app://doc"]) == -32602)
        let listed = try await result(wire, ListResources.name)
        #expect(listed.objectValue?["resources"]?.arrayValue?.count == 2)
        #expect(listed.objectValue?["nextCursor"] == nil)
        #expect(try await result(wire, ListResources.name, ["cursor": .null]) == listed)
        for invalid: Value in [123, true, ["a": "b"], []] {
            #expect(try await errorCode(wire, ListResources.name, ["cursor": invalid]) == -32602, "\(invalid)")
        }
        // A position in an application listing that this server does not
        // have is done: the skills continue, and the listing ends.
        let foreign = try #require(
            ResourceListingCursor(application: .page("x"), sources: [.skills: .page("1")]).encoded)
        let rest = try await result(wire, ListResources.name, ["cursor": .string(foreign)])
        #expect(rest.objectValue?["resources"]?.arrayValue?.count == 1)
        #expect(rest.objectValue?["nextCursor"] == nil)
    }

    @Test("resources/list: the first page has both listings, later pages continue each")
    func composite() async throws {
        let app = [Resource(name: "one", uri: "app://1"), Resource(name: "two", uri: "app://2")]
        let wire = try await server(appResources: app)
        defer { Task { await wire.stop() } }
        func uris(_ page: Value) -> [String] {
            page.objectValue?["resources"]?.arrayValue?.compactMap { $0.objectValue?["uri"]?.stringValue } ?? []
        }
        let first = try await result(wire, ListResources.name)
        #expect(uris(first) == ["app://1", "skill://pdf/SKILL.md", "skill://acme/refunds/SKILL.md"])
        let manifest = first.objectValue?["resources"]?.arrayValue?[1] ?? .null
        expectWire(
            manifest,
            matches: [
                "uri": "skill://pdf/SKILL.md", "name": "pdf", "description": "Does things",
                "mimeType": "text/markdown",
            ])
        let cursor = try #require(first.objectValue?["nextCursor"]?.stringValue)
        let second = try await result(wire, ListResources.name, ["cursor": .string(cursor)])
        #expect(uris(second) == ["app://2"])
        #expect(second.objectValue?["nextCursor"] == nil)
        for invalid in ["1", "a", "mcp-resources:", "mcp-resources:e30="] {
            #expect(try await errorCode(wire, ListResources.name, ["cursor": .string(invalid)]) == -32602, "\(invalid)")
        }

        let unlisted = try await server(listInResources: false, appResources: app, appPageSize: 5)
        defer { Task { await unlisted.stop() } }
        let only = try await result(unlisted, ListResources.name)
        #expect(uris(only) == ["app://1", "app://2"])
        #expect(only.objectValue?["nextCursor"] == nil)
    }

    @Test("resources/list: a paged catalog follows the application's last page")
    func compositePaged() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init()))
        await server.setHandler(for: ListResources.self) { params, _ in
            params.cursor == nil
                ? .init(resources: [Resource(name: "one", uri: "app://1")], nextCursor: "next")
                : .init(resources: [Resource(name: "two", uri: "app://2")])
        }
        await server.serveSkills(from: InMemorySkillCatalog([try package("a"), try package("b")], pageSize: 1))
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        var pages: [[String]] = []
        var cursor: String?
        repeat {
            let page = try await result(wire, ListResources.name, cursor.map { ["cursor": .string($0)] } ?? [:])
            pages.append(page.objectValue?["resources"]?.arrayValue?.compactMap { $0.objectValue?["uri"]?.stringValue } ?? [])
            cursor = page.objectValue?["nextCursor"]?.stringValue
        } while cursor != nil && pages.count < 10
        #expect(pages == [["app://1", "skill://a/SKILL.md"], ["app://2"], ["skill://b/SKILL.md"]])
    }

    @Test("resources/directory/read: children, -32602 for a file")
    func directory() async throws {
        let wire = try await server()
        defer { Task { await wire.stop() } }
        let root = try await result(wire, ReadResourceDirectory.name, ["uri": "skill://pdf"])
        expectWire(
            root,
            matches: [
                "resultType": "complete",
                "resources": [
                    ["uri": "skill://pdf/SKILL.md", "name": "SKILL.md", "mimeType": "text/markdown"],
                    ["uri": "skill://pdf/references", "name": "references", "mimeType": "inode/directory"],
                ],
            ])
        #expect(try await errorCode(wire, ReadResourceDirectory.name, ["uri": "skill://pdf/SKILL.md"]) == -32602)
    }

    @Test("Without the extension, skills/* and resources/directory/read are -32601")
    func undeclared() async throws {
        let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(resources: .init()))
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }
        for method in [ListSkills.name, GetSkill.name, ReadResourceDirectory.name] {
            #expect(try await errorCode(wire, method, ["uri": "skill://pdf/SKILL.md"]) == -32601, "\(method)")
        }
    }

    @Test("Through initialize: the extension in the capabilities, skills/list without resultType")
    func handshake() async throws {
        let wire = try await server()
        defer { Task { await wire.stop() } }
        let initialize: Value = [
            "jsonrpc": "2.0", "id": 0, "method": "initialize",
            "params": [
                "protocolVersion": .string(Version.v2025_11_25), "capabilities": [:],
                "clientInfo": ["name": "c", "version": "1"],
            ],
        ]
        let reply = try await wire.send(String(decoding: try JSONEncoder().encode(initialize), as: UTF8.self))
        let capabilities = reply.first?.objectValue?["result"]?.objectValue?["capabilities"]
        expectWire(try #require(capabilities), matches: ["extensions": [ExtensionID.skills: ["directoryRead": true]]])
        try await wire.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, expecting: 0)
        let listed = try await wire.send(#"{"jsonrpc":"2.0","id":1,"method":"skills/list","params":{}}"#)
        let result = try #require(listed.first?.objectValue?["result"]?.objectValue)
        #expect(result["skills"]?.arrayValue?.count == 2)
        #expect(result["resultType"] == nil)
    }

    @Test("serveSkills([SkillPackage]) serves list, get, read, and directory read")
    func serveSkillsArrayOverload() async throws {
        let server = Server(name: "skills-array", version: "1.0.0")
        await server.serveSkills([
            try package("pdf", ["references/FORMS.md": data("forms")]),
            try package("acme/refunds"),
        ])
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let listed = try await result(wire, ListSkills.name)
        let skillURIs = listed.objectValue?["skills"]?.arrayValue?.compactMap { $0.objectValue?["uri"]?.stringValue }
        #expect(skillURIs == ["skill://pdf/SKILL.md", "skill://acme/refunds/SKILL.md"])

        let got = try await result(wire, GetSkill.name, ["uri": "skill://acme/refunds/SKILL.md"])
        #expect(got.objectValue?["skill"]?.objectValue?["uri"] == "skill://acme/refunds/SKILL.md")

        let forms = try await result(wire, ReadResource.name, ["uri": "skill://pdf/references/FORMS.md"])
        expectWire(
            forms,
            matches: [
                "contents": [["uri": "skill://pdf/references/FORMS.md", "mimeType": "text/markdown", "text": "forms"]]
            ])

        let root = try await result(wire, ReadResourceDirectory.name, ["uri": "skill://pdf"])
        expectWire(
            root,
            matches: [
                "resources": [
                    ["uri": "skill://pdf/SKILL.md", "name": "SKILL.md", "mimeType": "text/markdown"],
                    ["uri": "skill://pdf/references", "name": "references", "mimeType": "inode/directory"],
                ]
            ])

        let listedResources = try await result(wire, ListResources.name)
        let resourceURIs = listedResources.objectValue?["resources"]?.arrayValue?.compactMap {
            $0.objectValue?["uri"]?.stringValue
        }
        #expect(resourceURIs == ["skill://pdf/SKILL.md", "skill://acme/refunds/SKILL.md"])
    }

    @Test("serveSkills([SkillPackage], listsInResources: false) serves skills/list without resources/list")
    func serveSkillsArrayUnlistedInResources() async throws {
        let server = Server(name: "skills-array-unlisted", version: "1.0.0")
        await server.serveSkills(
            [try package("pdf"), try package("acme/refunds")],
            listsInResources: false
        )
        let wire = WireExchange(server: server)
        try await wire.start()
        defer { Task { await wire.stop() } }

        let listedSkills = try await result(wire, ListSkills.name)
        let skillURIs = listedSkills.objectValue?["skills"]?.arrayValue?.compactMap {
            $0.objectValue?["uri"]?.stringValue
        }
        #expect(skillURIs == ["skill://pdf/SKILL.md", "skill://acme/refunds/SKILL.md"])

        let listedResources = try await result(wire, ListResources.name)
        let resourceURIs = listedResources.objectValue?["resources"]?.arrayValue?.compactMap {
            $0.objectValue?["uri"]?.stringValue
        }
        #expect(resourceURIs == [])
    }

    @Test("serveSkills returns -32602 for file/directory URIs shadowed by a nested skill")
    func shadowedCollisionWireErrors() async throws {
        let server = Server(name: "nested-collisions", version: "1.0.0")
        await server.serveSkills([
            try package("acme", ["billing": data("parent-file"), "sub/notes/old.md": data("old")]),
            try package("acme/billing"),
            try package("acme/sub", ["notes": data("child-file")]),
        ])
        let wire = WireExchange(server: server)
        try await wire.start()
        do {
            #expect(try await errorCode(wire, ReadResource.name, ["uri": "skill://acme/billing"]) == -32602)
            #expect(try await errorCode(wire, ReadResourceDirectory.name, ["uri": "skill://acme/sub/notes"]) == -32602)
            #expect(try await errorCode(wire, ReadResource.name, ["uri": "skill://acme/sub/notes/old.md"]) == -32602)
            let notes = try await result(wire, ReadResource.name, ["uri": "skill://acme/sub/notes"])
            expectWire(notes, matches: ["contents": [["uri": "skill://acme/sub/notes", "text": "child-file"]]])
        } catch {
            await wire.stop()
            throw error
        }
        await wire.stop()
    }
}

@Suite("Skill wire types")
struct SkillWireTests {
    @Test("Resources: a manifest, dynamic, or kept as unknown")
    func resources() throws {
        func decode(_ json: String) throws -> Skill {
            try JSONDecoder().decode(Skill.self, from: Data(json.utf8))
        }
        let base = #""uri":"skill://a/SKILL.md","frontmatter":{"name":"a","description":"d","icon":"data:image/png;base64,aGk="}"#
        let manifest = try decode("{\(base),\"resources\":[{\"uri\":\"skill://a/SKILL.md\",\"digest\":\"sha256:00\",\"size\":1}]}")
        #expect(manifest.resources == .manifest([SkillResource(uri: "skill://a/SKILL.md", digest: "sha256:00", size: 1)]))
        #expect(manifest.frontmatter["icon"] == .string("data:image/png;base64,aGk="))
        #expect(try decode("{\(base),\"resources\":\"dynamic\"}").resources == .dynamic)
        #expect(try decode("{\(base),\"resources\":\"static\"}").resources == .unknown("static"))
        #expect(try decode("{\(base)}").resources == .unknown(.null))

        let encoded = String(
            decoding: try JSONEncoder().encode(try decode("{\(base),\"resources\":\"dynamic\"}")), as: UTF8.self)
        #expect(encoded.contains(#""resources":"dynamic""#))
        #expect(encoded.contains(#""icon":"data:image\/png;base64,aGk=""#))
    }

    @Test("Skill.Resources.unknown round-trips cleanly")
    func unknownResourcesRoundTrip() throws {
        let stringSkill = Skill(
            uri: "skill://a/SKILL.md",
            frontmatter: ["name": "a", "description": "d"],
            resources: .unknown("static")
        )
        let stringWire = try wireString(stringSkill)
        #expect(
            stringWire
                == #"{"frontmatter":{"description":"d","name":"a"},"resources":"static","uri":"skill://a/SKILL.md"}"#
        )
        #expect(try JSONDecoder().decode(Skill.self, from: Data(stringWire.utf8)) == stringSkill)

        let objectSkill = Skill(
            uri: "skill://a/SKILL.md",
            frontmatter: ["name": "a", "description": "d"],
            resources: .unknown(.object(["kind": .string("future")]))
        )
        let objectWire = try wireString(objectSkill)
        #expect(
            objectWire
                == #"{"frontmatter":{"description":"d","name":"a"},"resources":{"kind":"future"},"uri":"skill://a/SKILL.md"}"#
        )
        #expect(try JSONDecoder().decode(Skill.self, from: Data(objectWire.utf8)) == objectSkill)

        let nullSkill = Skill(
            uri: "skill://a/SKILL.md",
            frontmatter: ["name": "a", "description": "d"],
            resources: .unknown(.null)
        )
        let nullWire = try wireString(nullSkill)
        #expect(nullWire == #"{"frontmatter":{"description":"d","name":"a"},"uri":"skill://a/SKILL.md"}"#)
        #expect(try JSONDecoder().decode(Skill.self, from: Data(nullWire.utf8)) == nullSkill)
    }

    @Test("Settings: declared as an object, with or without directoryRead")
    func settings() {
        #expect(SkillsExtensionSettings(extensions: nil) == nil)
        #expect(SkillsExtensionSettings(extensions: [ExtensionID.skills: [:]]) == SkillsExtensionSettings())
        #expect(SkillsExtensionSettings(extensions: [ExtensionID.skills: ["directoryRead": true]])?.directoryRead == true)
        for value: Value in [.null, false, true, "skills", []] {
            #expect(SkillsExtensionSettings(extensions: [ExtensionID.skills: value]) == nil, "\(value)")
        }
    }
}
