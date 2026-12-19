import Foundation

// Serving skills (SEP-2640): the catalog a server consults, the packages an
// in-memory catalog holds, and `Server.serveSkills`.

/// A source of skills for a server (SEP-2640).
///
/// ``Server/serveSkills(from:listsInResources:)`` answers `skills/list`,
/// `skills/get` and, when ``supportsDirectoryRead`` is true,
/// `resources/directory/read` from the catalog, and consults it for
/// `resources/read` before the application's handler. ``InMemorySkillCatalog``
/// serves ``SkillPackage``s; another conformance can generate entries, page
/// a large catalog, or serve skills whose `resources` is
/// ``Skill/Resources/dynamic``.
public protocol SkillCatalog: Sendable {
    /// Whether the catalog answers ``readDirectory(uri:cursor:context:)``; the server
    /// then declares `directoryRead`. Defaults to `false`.
    var supportsDirectoryRead: Bool { get }

    /// Returns a page of the skill listing.
    ///
    /// A page may be empty or partial: a skill that is not listed is still
    /// served by URI.
    ///
    /// - Parameters:
    ///   - cursor: The pagination cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `skills/list` request.
    /// - Returns: A page of skills and an optional cursor for the next page.
    /// - Throws: An error such as ``MCPError/invalidParams(_:)`` when `cursor` is invalid.
    func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result

    /// Returns the entry of the skill whose `SKILL.md` is at `uri`, or `nil`
    /// when the catalog serves no such skill.
    ///
    /// - Parameters:
    ///   - uri: The `SKILL.md` URI of the skill to look up.
    ///   - context: The context of the incoming `skills/get` request.
    /// - Returns: The matching ``Skill``, or `nil` when no skill has that URI.
    /// - Throws: An error if the catalog fails to load or authorize access to the skill.
    func skill(uri: String, context: Server.HandlerContext) async throws -> Skill?

    /// Returns the contents of a skill file, or `nil` when `uri` is not served
    /// by this catalog.
    ///
    /// When this method returns `nil`, the server forwards `resources/read` to
    /// the application's handler.
    ///
    /// - Parameters:
    ///   - uri: The URI of the resource to read.
    ///   - context: The context of the incoming `resources/read` request.
    /// - Returns: The file contents, or `nil` if `uri` does not belong to a skill in this catalog.
    /// - Throws: An error if reading or authorizing the resource fails.
    func readResource(uri: String, context: Server.HandlerContext) async throws -> ReadResource.Result?

    /// Returns the children of the directory at `uri`, or `nil` when `uri` is
    /// not a directory.
    ///
    /// Defaults to `nil`.
    ///
    /// - Parameters:
    ///   - uri: The directory URI to read.
    ///   - cursor: The pagination cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `resources/directory/read` request.
    /// - Returns: A page of child resources, or `nil` if `uri` is not a directory in this catalog.
    /// - Throws: An error such as ``MCPError/invalidParams(_:)`` when `cursor` is invalid.
    func readDirectory(uri: String, cursor: String?, context: Server.HandlerContext) async throws -> ReadResourceDirectory.Result?

    /// Returns a page of the skills' `SKILL.md` resources for `resources/list`.
    ///
    /// Defaults to one resource per listed skill, using its name, description,
    /// and `text/markdown` MIME type.
    ///
    /// - Parameters:
    ///   - cursor: The pagination cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `resources/list` request.
    /// - Returns: A page of `SKILL.md` resources and an optional next cursor.
    /// - Throws: An error if listing skills or resources fails.
    func listResources(cursor: String?, context: Server.HandlerContext) async throws -> ListResources.Result
}

extension SkillCatalog {
    /// `false`: no directory reads.
    public var supportsDirectoryRead: Bool { false }

    /// Returns `nil`, indicating no directory reads are supported.
    ///
    /// - Parameters:
    ///   - uri: The directory URI to read.
    ///   - cursor: The pagination cursor, ignored by the default implementation.
    ///   - context: The context of the incoming request.
    /// - Returns: Always `nil`.
    /// - Throws: Never throws in the default implementation.
    public func readDirectory(uri: String, cursor: String?, context: Server.HandlerContext) async throws -> ReadResourceDirectory.Result? {
        nil
    }

    /// Returns the `SKILL.md` resource of each skill on the page from ``listSkills(cursor:context:)``.
    ///
    /// - Parameters:
    ///   - cursor: The pagination cursor forwarded to ``listSkills(cursor:context:)``.
    ///   - context: The context of the incoming `resources/list` request.
    /// - Returns: A page of `SKILL.md` resources matching the skills page.
    /// - Throws: Any error thrown by ``listSkills(cursor:context:)``.
    public func listResources(cursor: String?, context: Server.HandlerContext) async throws -> ListResources.Result {
        let page = try await listSkills(cursor: cursor, context: context)
        return ListResources.Result(resources: page.skills.map(\.manifestResource), nextCursor: page.nextCursor)
    }
}

extension Skill {
    /// The skill's `SKILL.md` as a resource: the frontmatter's name and
    /// description, `text/markdown`, and its size when the manifest has it.
    ///
    /// - Complexity: O(*n*), where *n* is the number of files in the manifest.
    public var manifestResource: Resource {
        var size: Int?
        if case .manifest(let files) = resources { size = files.first { $0.uri == uri }?.size }
        let segment = rootURI.flatMap { $0.split(separator: "/").last.map(String.init) }
        return Resource(
            name: name ?? segment ?? Skill.manifestFileName, uri: uri, description: description,
            mimeType: SkillPackage.markdownMIMEType, size: size)
    }
}

// MARK: - Packages

/// A skill's files, checked and ready to serve: the skill path, the files
/// by relative path, and the entry computed from them.
///
/// Creating one checks what SEP-2640 requires of a skill: a `SKILL.md` at
/// the root whose YAML frontmatter has a `name` and a `description`; a name
/// of at most 64 lowercase letters, digits and single hyphens that is the
/// last segment of the path; relative file paths that stay in the skill,
/// none of them also the directory of another; and, unless
/// `enforcesLimits` is false, at most 512 files and 16 MiB.
public struct SkillPackage: Sendable {
    /// Where the skill is in the server's namespace, such as `git-workflow`
    /// or `acme/billing/refunds`. The last segment is the skill's name.
    public let path: String
    /// The URI scheme, `skill` by default.
    public let scheme: String
    /// The files, keyed by their path relative to the skill's root, such as
    /// `SKILL.md` or `references/FORMS.md`.
    public let files: [String: Data]
    /// The entry `skills/list` and `skills/get` return.
    public let skill: Skill

    /// The MIME type of `SKILL.md` and other Markdown files.
    public static let markdownMIMEType = "text/markdown"

    /// The error thrown for a skill that cannot be served.
    public struct ValidationError: Error, LocalizedError, Hashable, Sendable, CustomStringConvertible {
        /// What is wrong.
        public let message: String
        /// A textual description of the error.
        public var description: String { message }
        /// The message, for `localizedDescription`.
        public var errorDescription: String? { message }

        /// Creates a skill validation error.
        ///
        /// - Parameter message: A human-readable description of what is wrong.
        public init(_ message: String) { self.message = message }
    }

    /// Creates a skill package from in-memory `files` at `path`.
    ///
    /// - Parameters:
    ///   - path: See ``path``.
    ///   - files: See ``files``.
    ///   - scheme: See ``scheme``. Defaults to `"skill"`.
    ///   - enforcesLimits: Whether to enforce the SEP-2640 file count and total size limits. Defaults to `true`.
    /// - Throws: ``ValidationError`` when the skill does not follow SEP-2640.
    public init(path: String, files: [String: Data], scheme: String = "skill", enforcesLimits: Bool = true) throws {
        try Self.checkScheme(scheme)
        let segments = try Self.pathSegments(path)
        guard let manifest = files[Skill.manifestFileName] else {
            throw ValidationError("\(path): no \(Skill.manifestFileName) at the root")
        }
        guard let document = String(data: manifest, encoding: .utf8) else {
            throw ValidationError("\(path)/\(Skill.manifestFileName) is not UTF-8")
        }
        let frontmatter: [String: Value]
        do {
            frontmatter = try SkillFrontmatter.parseSynchronously(document: document)
        } catch {
            throw ValidationError("\(path)/\(Skill.manifestFileName): \(error)")
        }
        guard let name = frontmatter["name"]?.stringValue, !name.isEmpty else {
            throw ValidationError("\(path)/\(Skill.manifestFileName): the frontmatter has no name")
        }
        guard let description = frontmatter["description"]?.stringValue, !description.isEmpty else {
            throw ValidationError("\(path)/\(Skill.manifestFileName): the frontmatter has no description")
        }
        guard Self.isValidName(name) else {
            throw ValidationError(
                "\(path): the name \(name) is not 1 to 64 lowercase letters, digits and single hyphens")
        }
        guard segments.last == name else {
            throw ValidationError("\(path): the last segment of the path must be the name, \(name)")
        }
        if enforcesLimits {
            try Self.checkLimits(path: path, count: files.count, total: files.values.reduce(0) { $0 + $1.count })
        }
        let root = "\(scheme)://\(segments.joined(separator: "/"))"
        var entries: [SkillResource] = []
        for (relative, data) in files.sorted(by: { Self.manifestFirst($0.key, $1.key) }) {
            let components = try Self.fileComponents(relative, in: path)
            for depth in 1..<components.count where files[components[..<depth].joined(separator: "/")] != nil {
                throw ValidationError(
                    "\(path): \(components[..<depth].joined(separator: "/")) is a file and the directory of \(relative)")
            }
            let uri = root + "/" + components.map(Self.percentEncoded).joined(separator: "/")
            entries.append(SkillResource(uri: uri, data: data))
        }
        self.path = segments.joined(separator: "/")
        self.scheme = scheme
        self.files = files
        self.skill = Skill(
            uri: root + "/" + Skill.manifestFileName, frontmatter: frontmatter, resources: .manifest(entries))
    }

    /// Creates a skill package from the files in `directory` at `path`.
    ///
    /// Reads every regular file under the directory. Names that start with
    /// `.` (`.git`, `.DS_Store`) are skipped, and so is a symbolic link that
    /// leads out of the directory, or to a file under such a name inside it
    /// (`config -> .git/config`). With `enforcesLimits`, the file count and
    /// sizes are checked before any file is read.
    ///
    /// - Parameters:
    ///   - path: See ``path``.
    ///   - directory: The root directory on disk containing the skill's files.
    ///   - scheme: See ``scheme``. Defaults to `"skill"`.
    ///   - enforcesLimits: Whether to enforce the SEP-2640 file count and total size limits. Defaults to `true`.
    /// - Throws: ``ValidationError`` when the skill does not follow SEP-2640, or
    ///   any error thrown while reading `directory` or its files.
    public init(path: String, directory: URL, scheme: String = "skill", enforcesLimits: Bool = true) throws {
        try self.init(
            path: path, files: try Self.readFiles(in: directory, path: path, enforcesLimits: enforcesLimits),
            scheme: scheme, enforcesLimits: enforcesLimits)
    }

    /// The file at `uri`, with its MIME type.
    ///
    /// Each segment below the root is percent-decoded on its own; one that
    /// is empty or decodes to text with a `/` names no file, as the manifest
    /// encodes each component and the client refuses such a URI.
    func file(at uri: String) -> (data: Data, mimeType: String)? {
        let prefix = skill.rootURI.map { $0 + "/" } ?? ""
        guard uri.hasPrefix(prefix) else { return nil }
        var components: [String] = []
        for segment in uri.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false) {
            guard !segment.isEmpty, let decoded = segment.removingPercentEncoding, !decoded.contains("/")
            else { return nil }
            components.append(decoded)
        }
        let relative = components.joined(separator: "/")
        guard let data = files[relative] else { return nil }
        return (data, Self.mimeType(of: relative))
    }

    // MARK: Rules

    /// The Agent Skills naming rule.
    static func isValidName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...64).contains(bytes.count), bytes.first != UInt8(ascii: "-"), bytes.last != UInt8(ascii: "-")
        else { return false }
        var previous: UInt8 = 0
        for byte in bytes {
            let allowed = (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D
            guard allowed, !(byte == 0x2D && previous == 0x2D) else { return false }
            previous = byte
        }
        return true
    }

    private static func checkScheme(_ scheme: String) throws {
        let bytes = Array(scheme.utf8)
        let valid =
            bytes.first.map { ($0 >= 0x61 && $0 <= 0x7A) } == true
            && bytes.allSatisfy {
                ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2B || $0 == 0x2D || $0 == 0x2E
            }
        guard valid else { throw ValidationError("\(scheme) is not a URI scheme") }
    }

    /// The segments of a skill path: unreserved URI characters only.
    private static func pathSegments(_ path: String) throws -> [String] {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != "..",
                segment.unicodeScalars.allSatisfy({ unreserved.contains($0) })
            else {
                throw ValidationError(
                    "\(path): a skill path is segments of letters, digits, -, ., _ and ~, separated by /")
            }
        }
        return segments
    }

    /// The components of a relative file path that stays inside the skill.
    private static func fileComponents(_ relative: String, in path: String) throws -> [String] {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !relative.contains("\\"), !relative.contains("\0"),
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else {
            throw ValidationError("\(path): \(relative) is not a relative path inside the skill")
        }
        return components
    }

    private static let unreserved = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func percentEncoded(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: unreserved) ?? component
    }

    private static func manifestFirst(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == Skill.manifestFileName { return rhs != lhs }
        if rhs == Skill.manifestFileName { return false }
        return lhs < rhs
    }

    // MARK: Files

    private static func checkLimits(path: String, count: Int, total: Int) throws {
        guard count <= Skill.maximumResourceCount, total <= Skill.maximumTotalByteCount else {
            throw ValidationError(
                "\(path): \(count) files and \(total) bytes; hosts need accept only \(Skill.maximumResourceCount) files and \(Skill.maximumTotalByteCount) bytes"
            )
        }
    }

    /// Whether a path below the skill directory has a component that starts
    /// with `.`.
    private static func isHidden(_ relative: Substring) -> Bool {
        relative.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    private static func readFiles(in directory: URL, path: String, enforcesLimits: Bool) throws -> [String: Data] {
        var visitedCount = 0
        return try readFiles(in: directory, path: path, enforcesLimits: enforcesLimits, visitedCount: &visitedCount)
    }

    static func readFiles(
        in directory: URL,
        path: String,
        enforcesLimits: Bool,
        visitedCount: inout Int
    ) throws -> [String: Data] {
        let root = directory.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let manager = FileManager.default
        // Verify `root` is a readable directory before enumerating; enumerator(at:)
        // returns nil without throwing for missing or unreadable roots.
        _ = try manager.contentsOfDirectory(atPath: root.path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard
            let enumerator = manager.enumerator(
                at: root,
                includingPropertiesForKeys: keys,
                options: []
            )
        else {
            return [:]
        }
        var found: [(relative: String, url: URL)] = []
        var total = 0
        while let entry = enumerator.nextObject() as? URL {
            visitedCount += 1
            let entryValues = try? entry.resourceValues(forKeys: Set(keys))
            let isRealDirectory = entryValues?.isDirectory == true && entryValues?.isSymbolicLink != true
            if entry.lastPathComponent.hasPrefix(".") {
                if isRealDirectory {
                    enumerator.skipDescendants()
                }
                continue
            }
            if isRealDirectory {
                continue
            }
            // Resolve the parent directory (never a symlink) so `/private`
            // normalization on Darwin matches `root` while preserving any
            // symlink leaf name in `relative`.
            let normalizedEntry = entry.deletingLastPathComponent()
                .resolvingSymlinksInPath()
                .appendingPathComponent(entry.lastPathComponent)
            let entryPath = normalizedEntry.path
            guard entryPath.hasPrefix(rootPath) else { continue }
            let relative = String(entryPath.dropFirst(rootPath.count))
            guard !relative.isEmpty, !isHidden(relative[...]) else { continue }
            // A link is followed only when it stays in the directory and its
            // target is not hidden either: `env -> .env` is skipped as `.env`
            // is.
            let resolved = root.appendingPathComponent(relative).resolvingSymlinksInPath()
            let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard resolved.path.hasPrefix(rootPath), !isHidden(resolved.path.dropFirst(rootPath.count)),
                values?.isRegularFile == true
            else { continue }
            found.append((relative, resolved))
            let (sum, overflow) = total.addingReportingOverflow(values?.fileSize ?? 0)
            total = overflow ? .max : sum
        }
        if enforcesLimits { try checkLimits(path: path, count: found.count, total: total) }
        var files: [String: Data] = [:]
        for file in found { files[file.relative] = try Data(contentsOf: file.url) }
        return files
    }

    /// The MIME type of a file, from its extension.
    static func mimeType(of relative: String) -> String {
        let name = relative.split(separator: "/").last.map(String.init) ?? relative
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "text/plain" }
        return mimeTypes[name[name.index(after: dot)...].lowercased()] ?? "application/octet-stream"
    }

    private static let mimeTypes: [String: String] = [
        "md": markdownMIMEType, "markdown": markdownMIMEType, "txt": "text/plain", "text": "text/plain",
        "html": "text/html", "htm": "text/html", "css": "text/css", "csv": "text/csv",
        "xml": "application/xml", "json": "application/json", "yaml": "application/yaml",
        "yml": "application/yaml", "toml": "application/toml", "js": "text/javascript",
        "mjs": "text/javascript", "ts": "text/x-typescript", "py": "text/x-python", "rb": "text/x-ruby",
        "sh": "text/x-shellscript", "swift": "text/x-swift", "go": "text/x-go", "rs": "text/x-rust",
        "java": "text/x-java", "c": "text/x-c", "h": "text/x-c", "sql": "application/sql",
        "pdf": "application/pdf", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "gif": "image/gif", "webp": "image/webp", "svg": "image/svg+xml", "zip": "application/zip",
    ]

    /// Contents as text when the bytes are UTF-8 and the type is textual, as
    /// a blob otherwise: the digest covers the bytes either way.
    static func contents(_ data: Data, uri: String, mimeType: String) -> Resource.Content {
        let textual =
            mimeType.hasPrefix("text/") || mimeType == "application/json" || mimeType == "application/yaml"
            || mimeType == "application/xml" || mimeType == "application/toml" || mimeType == "application/sql"
            || mimeType == "image/svg+xml"
        if textual, let text = String(data: data, encoding: .utf8), Data(text.utf8) == data {
            return .text(text, uri: uri, mimeType: mimeType)
        }
        return .binary(data, uri: uri, mimeType: mimeType)
    }
}

// MARK: - In-memory catalog

/// A catalog of ``SkillPackage``s, held in memory, that answers directory
/// reads.
///
/// Every directory of the skills' namespace is a directory resource: each
/// skill's root and subdirectories, and the prefixes of skill paths, such
/// as `skill://acme` for `acme/billing/refunds`. After ``add(_:)``,
/// ``remove(uri:)``, or ``replaceSkills(with:)``
/// changes the catalog, send a `ResourceListChangedNotification`, and declare
/// `[.resources(listChanged: true)]` when you create the server:
/// ``Server/serveSkills(from:listsInResources:)`` declares `resources` without it.
public actor InMemorySkillCatalog: SkillCatalog {
    /// Directory reads are answered.
    public nonisolated var supportsDirectoryRead: Bool { true }

    /// The skills, in listing order.
    public private(set) var skills: [SkillPackage] = []

    private struct IndexedFile: Sendable {
        let rootPrefix: String
        let data: Data
        let mimeType: String
    }

    private struct IndexState: Sendable {
        let bySkillURI: [String: SkillPackage]
        let directories: [String: [Resource]]
        let filesByURI: [String: IndexedFile]
        let filesByDecodedURI: [String: IndexedFile]
        let schemes: Set<String>
        let hasNonASCIIPaths: Bool
    }

    private let pageSize: Int
    private var bySkillURI: [String: SkillPackage] = [:]
    private var directories: [String: [Resource]] = [:]
    private var filesByURI: [String: IndexedFile] = [:]
    private var filesByDecodedURI: [String: IndexedFile] = [:]
    private var schemes: Set<String> = []
    private var hasNonASCIIPaths: Bool = false

    /// Creates a catalog of `skills`, listed `pageSize` at a time.
    ///
    /// A later package with the same skill URI as an earlier one replaces it.
    ///
    /// - Parameters:
    ///   - skills: The initial skill packages in listing order.
    ///   - pageSize: The maximum number of entries returned per page. Values less
    ///     than `1` are clamped to `1`. Defaults to `100`.
    public init(_ skills: [SkillPackage] = [], pageSize: Int = 100) {
        self.pageSize = max(1, pageSize)
        let skills = Self.deduplicated(skills)
        let state = Self.index(skills)
        self.skills = skills
        self.bySkillURI = state.bySkillURI
        self.directories = state.directories
        self.filesByURI = state.filesByURI
        self.filesByDecodedURI = state.filesByDecodedURI
        self.schemes = state.schemes
        self.hasNonASCIIPaths = state.hasNonASCIIPaths
    }

    /// Replaces the catalog's skills.
    ///
    /// A later package with the same skill URI as an earlier one replaces it.
    ///
    /// - Parameter skills: The replacement skill packages in listing order.
    public func replaceSkills(with skills: [SkillPackage]) {
        self.skills = Self.deduplicated(skills)
        applyIndex(Self.index(self.skills))
    }

    /// Adds `skill` to the catalog, replacing any existing package with the
    /// same skill URI in place.
    ///
    /// Listing order is preserved when replacing an existing skill; new skills
    /// are appended to ``skills``. When mutating the catalog after
    /// ``Server/start(transport:)``, send a ``ResourceListChangedNotification``
    /// and declare `[.resources(listChanged: true)]` when you create the
    /// server.
    ///
    /// - Parameter skill: The skill package to add or replace.
    public func add(_ skill: SkillPackage) {
        if let index = skills.firstIndex(where: { $0.skill.uri == skill.skill.uri }) {
            skills[index] = skill
        } else {
            skills.append(skill)
        }
        applyIndex(Self.index(skills))
    }

    /// Removes the skill package whose manifest URI equals `uri`.
    ///
    /// When mutating the catalog after ``Server/start(transport:)``, send a
    /// ``ResourceListChangedNotification`` and declare
    /// `[.resources(listChanged: true)]` when you create the server.
    ///
    /// - Parameter uri: The `SKILL.md` URI of the skill package to remove.
    /// - Returns: `true` if a skill was removed; `false` otherwise.
    @discardableResult
    public func remove(uri: String) -> Bool {
        guard let index = skills.firstIndex(where: { $0.skill.uri == uri }) else {
            return false
        }
        skills.remove(at: index)
        applyIndex(Self.index(skills))
        return true
    }

    private func applyIndex(_ state: IndexState) {
        bySkillURI = state.bySkillURI
        directories = state.directories
        filesByURI = state.filesByURI
        filesByDecodedURI = state.filesByDecodedURI
        schemes = state.schemes
        hasNonASCIIPaths = state.hasNonASCIIPaths
    }

    /// The last package of each skill URI, in the order of the last ones.
    private static func deduplicated(_ skills: [SkillPackage]) -> [SkillPackage] {
        var seen = Set<String>()
        return skills.reversed().filter { seen.insert($0.skill.uri).inserted }.reversed()
    }

    /// Returns a page of the skills, in listing order.
    ///
    /// - Parameters:
    ///   - cursor: The offset cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `skills/list` request.
    /// - Returns: A page of skills and an optional cursor for the next page.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` is not a valid page offset.
    public func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result {
        let start = try offset(cursor, count: skills.count)
        let end = start + min(pageSize, skills.count - start)
        return ListSkills.Result(
            skills: skills[start..<end].map(\.skill), nextCursor: end < skills.count ? String(end) : nil)
    }

    /// Returns the entry of the skill whose `SKILL.md` is at `uri`, or `nil`.
    ///
    /// - Parameters:
    ///   - uri: The `SKILL.md` URI of the skill to look up.
    ///   - context: The context of the incoming `skills/get` request.
    /// - Returns: The matching ``Skill``, or `nil` when no skill has that URI.
    public func skill(uri: String, context: Server.HandlerContext) async -> Skill? {
        bySkillURI[uri]?.skill
    }

    /// Returns the contents of the skill file at `uri`, or `nil`.
    ///
    /// - Parameters:
    ///   - uri: The URI of the resource to read.
    ///   - context: The context of the incoming `resources/read` request.
    /// - Returns: The file contents, or `nil` if no skill in this catalog owns `uri`.
    public func readResource(uri: String, context: Server.HandlerContext) async -> ReadResource.Result? {
        if let file = filesByURI[uri] {
            return ReadResource.Result(
                contents: [SkillPackage.contents(file.data, uri: uri, mimeType: file.mimeType)])
        }
        guard let delimiter = uri.range(of: "://") else { return nil }
        let scheme = uri[..<delimiter.lowerBound]
        guard schemes.contains(where: { $0 == scheme }) else { return nil }
        let rest = uri[delimiter.upperBound...]
        // Alternate percent-encodings (e.g. `%61` for `a`), unencoded sub-delims/spaces/UTF-8
        // (e.g. `v1+beta.md`, `café.md`), and Unicode canonical equivalents (NFC/NFD, U+212A/K)
        // resolve in O(1) via `filesByDecodedURI` while enforcing that the skill root prefix
        // itself was not percent-encoded.
        guard let decoded = Self.decodeURI(scheme: scheme, rest: rest, allowAllASCII: hasNonASCIIPaths),
            let file = filesByDecodedURI[decoded]
        else { return nil }
        if uri.hasPrefix(file.rootPrefix) {
            return ReadResource.Result(
                contents: [SkillPackage.contents(file.data, uri: uri, mimeType: file.mimeType)])
        }
        for package in skills {
            if let (data, mimeType) = package.file(at: uri) {
                return ReadResource.Result(
                    contents: [SkillPackage.contents(data, uri: uri, mimeType: mimeType)])
            }
        }
        return nil
    }

    /// Returns a page of the children of the directory at `uri`, or `nil`.
    ///
    /// - Parameters:
    ///   - uri: The directory URI to read.
    ///   - cursor: The offset cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `resources/directory/read` request.
    /// - Returns: A page of child resources, or `nil` if `uri` is not a directory in this catalog.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` is not a valid page offset.
    public func readDirectory(uri: String, cursor: String?, context: Server.HandlerContext) async throws -> ReadResourceDirectory.Result? {
        guard let children = directories[uri] else { return nil }
        let start = try offset(cursor, count: children.count)
        let end = start + min(pageSize, children.count - start)
        return ReadResourceDirectory.Result(
            resources: Array(children[start..<end]), nextCursor: end < children.count ? String(end) : nil)
    }

    /// The offset a cursor names in a collection of `count` elements: at
    /// most `count`, which is an empty page.
    private func offset(_ cursor: String?, count: Int) throws -> Int {
        guard let cursor else { return 0 }
        guard let offset = Int(cursor), (0...count).contains(offset) else {
            throw MCPError.invalidParams("Invalid cursor")
        }
        return offset
    }

    private static func index(_ skills: [SkillPackage]) -> IndexState {
        var bySkillURI: [String: SkillPackage] = [:]
        var children: [String: [String: Resource]] = [:]
        var filesByURI: [String: IndexedFile] = [:]
        var filesByDecodedURI: [String: IndexedFile] = [:]
        var schemes: Set<String> = []
        var hasNonASCIIPaths = false
        for package in skills {
            schemes.insert(package.scheme)
            if !hasNonASCIIPaths, package.path.utf8.contains(where: { $0 >= 0x80 }) {
                hasNonASCIIPaths = true
            }
            bySkillURI[package.skill.uri] = package
            let rootPrefix = package.skill.rootURI.map { $0 + "/" } ?? ""
            let base = package.path.split(separator: "/").map(String.init)
            for (relative, data) in package.files {
                if !hasNonASCIIPaths, relative.utf8.contains(where: { $0 >= 0x80 }) {
                    hasNonASCIIPaths = true
                }
                let components = base + relative.split(separator: "/").map(String.init)
                let mimeType = SkillPackage.mimeType(of: relative)
                let fileURI = uri(package.scheme, components[...])
                let decodedURI = "\(package.scheme)://" + components.joined(separator: "/")
                // First package in listing order wins across canonically equivalent Unicode paths;
                // never index a lower-precedence package's alternate byte encoding into `filesByURI`.
                if filesByDecodedURI[decodedURI] == nil {
                    let indexed = IndexedFile(rootPrefix: rootPrefix, data: data, mimeType: mimeType)
                    filesByDecodedURI[decodedURI] = indexed
                    filesByURI[fileURI] = indexed
                }
                for depth in 1..<components.count {
                    let parent = uri(package.scheme, components[..<depth])
                    let name = components[depth]
                    let child = uri(package.scheme, components[...depth])
                    if depth == components.count - 1 {
                        children[parent, default: [:]][name] = Resource(
                            name: name, uri: child, mimeType: mimeType, size: data.count)
                    } else if children[parent]?[name] == nil {
                        children[parent, default: [:]][name] = Resource(
                            name: name, uri: child, mimeType: ReadResourceDirectory.directoryMIMEType)
                    }
                }
            }
        }
        let directories = children.mapValues { $0.values.sorted { $0.name < $1.name } }
        return IndexState(
            bySkillURI: bySkillURI,
            directories: directories,
            filesByURI: filesByURI,
            filesByDecodedURI: filesByDecodedURI,
            schemes: schemes,
            hasNonASCIIPaths: hasNonASCIIPaths)
    }

    @inline(__always)
    private static func isRFC3986UnreservedByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) // A-Z
            || (b >= 0x61 && b <= 0x7A) // a-z
            || (b >= 0x30 && b <= 0x39) // 0-9
            || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E // - . _ ~
    }

    private static func decodeURI(
        scheme: Substring,
        rest: Substring,
        allowAllASCII: Bool
    ) -> String? {
        guard !rest.isEmpty else { return nil }
        // Fast reject: when the catalog has only ASCII paths and every byte in `rest` is already
        // canonical RFC 3986 unreserved or `/`, the URI cannot match any canonically equivalent
        // entry after `filesByURI[uri]` already missed. When the catalog contains non-ASCII paths
        // (e.g. U+212A KELVIN SIGN canonically equivalent to ASCII `K`), check `filesByDecodedURI`.
        var needsDecoding = false
        for b in rest.utf8 {
            if b != 0x2F && !isRFC3986UnreservedByte(b) {
                needsDecoding = true
                break
            }
        }
        if !needsDecoding {
            return allowAllASCII ? "\(scheme)://\(rest)" : nil
        }

        var decodedSegments: [String] = []
        for segment in rest.split(separator: "/", omittingEmptySubsequences: false) {
            guard !segment.isEmpty else { return nil }
            if segment.utf8.allSatisfy(isRFC3986UnreservedByte) {
                decodedSegments.append(String(segment))
                continue
            }
            guard let decoded = segment.removingPercentEncoding, !decoded.contains("/") else {
                return nil
            }
            decodedSegments.append(decoded)
        }
        return "\(scheme)://" + decodedSegments.joined(separator: "/")
    }

    private static func uri(_ scheme: String, _ components: ArraySlice<String>) -> String {
        "\(scheme)://" + components.map(SkillPackage.percentEncoded).joined(separator: "/")
    }
}

// MARK: - Server

extension Server {
    /// Serves the skills of `catalog` (SEP-2640). Call it before `start(transport:)`.
    ///
    /// The server declares the `io.modelcontextprotocol/skills` extension,
    /// with `directoryRead` when the catalog supports it, and the `resources`
    /// capability; it answers `skills/list`, `skills/get` (-32602 for a URI
    /// that is not a skill) and `resources/directory/read`. A `resources/read`
    /// of a skill file is answered from the catalog, before the application's
    /// handler, which never sees it: an access check in that handler does not
    /// cover skill files. Check access in the catalog with `context`, or refuse
    /// the client in the ``Server/AdmissionCheck`` passed to `Server.init`.
    /// With `listsInResources`, `resources/list` includes the skills'
    /// `SKILL.md` resources: the first page is the application handler's
    /// first page and the skills' first page, so a client that reads one
    /// page sees both; the cursors are the server's own.
    ///
    /// Call it before the server starts. This always advertises the skills
    /// extension, even when you pass explicit `capabilities:` to `Server.init`.
    ///
    /// - Parameters:
    ///   - catalog: The skill catalog serving skills and skill files.
    ///   - listsInResources: Whether `resources/list` includes the skills'
    ///     `SKILL.md` resources alongside application resources. Defaults to `true`.
    public func serveSkills(from catalog: some SkillCatalog, listsInResources: Bool = true) {
        precondition(!isRunning, "Call serveSkills(from:listsInResources:) before start(transport:)")
        installSkills(catalog, listInResources: listsInResources)
    }

    /// Serves `skills` from an in-memory catalog (SEP-2640). Call it before `start(transport:)`.
    ///
    /// Wraps `skills` in an ``InMemorySkillCatalog`` and forwards to
    /// ``serveSkills(from:listsInResources:)``.
    ///
    /// - Parameters:
    ///   - skills: The skill packages to serve, in listing order.
    ///   - listsInResources: Whether `resources/list` includes the skills'
    ///     `SKILL.md` resources alongside application resources. Defaults to `true`.
    public func serveSkills(_ skills: [SkillPackage], listsInResources: Bool = true) {
        serveSkills(from: InMemorySkillCatalog(skills), listsInResources: listsInResources)
    }
}
