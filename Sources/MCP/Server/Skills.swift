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
        guard let manifest = files.exactValue(forKey: Skill.manifestFileName) else {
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
        let exactFilePaths = Set(files.keys.map(ExactString.init))
        for (relative, data) in files.sorted(by: { Self.manifestFirst($0.key, $1.key) }) {
            let components = try Self.fileComponents(relative, in: path)
            for depth in 1..<components.count
            where exactFilePaths.contains(ExactString(components[..<depth].joined(separator: "/"))) {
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
        guard let root = skill.rootURI else { return nil }
        let prefix = root + "/"
        guard uri.utf8.starts(with: prefix.utf8) else { return nil }
        let remainderStart = uri.utf8.index(uri.utf8.startIndex, offsetBy: prefix.utf8.count)
        var components: [String] = []
        for segment in Self.splitUTF8Path(uri[remainderStart...]) {
            guard !segment.isEmpty,
                let decoded = Self.percentDecoded(segment),
                !decoded.utf8.contains(UInt8(ascii: "/"))
            else { return nil }
            components.append(decoded)
        }
        let relative = components.joined(separator: "/")
        guard let data = files.exactValue(forKey: relative) else { return nil }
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
        let components = splitUTF8Path(relative[...]).map(String.init)
        guard !relative.utf8.contains(UInt8(ascii: "\\")), !relative.utf8.contains(0),
            components.allSatisfy({ !$0.isEmpty && !$0.isExactly(".") && !$0.isExactly("..") })
        else {
            throw ValidationError("\(path): \(relative) is not a relative path inside the skill")
        }
        return components
    }

    /// Splits `path` on ASCII `/` (`0x2F`) bytes rather than extended grapheme
    /// clusters, so a combining mark following `/` cannot swallow the separator.
    static func splitUTF8Path(_ path: Substring) -> [Substring] {
        let utf8 = path.utf8
        var segments: [Substring] = []
        var segmentStart = utf8.startIndex
        var index = segmentStart
        while index < utf8.endIndex {
            if utf8[index] == UInt8(ascii: "/") {
                segments.append(path[segmentStart..<index])
                index = utf8.index(after: index)
                segmentStart = index
            } else {
                index = utf8.index(after: index)
            }
        }
        segments.append(path[segmentStart..<utf8.endIndex])
        return segments
    }

    private static let unreserved = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func percentEncoded(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: unreserved) ?? component
    }

    static func isUnreservedASCII(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
    }

    /// Percent-decodes a single URI path segment using strict UTF-8 validation,
    /// avoiding platform differences in Foundation's `removingPercentEncoding`.
    static func percentDecoded(_ segment: Substring) -> String? {
        let utf8 = segment.utf8
        guard utf8.contains(UInt8(ascii: "%")) else { return String(segment) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count)
        var index = utf8.startIndex
        while index < utf8.endIndex {
            let byte = utf8[index]
            if byte == UInt8(ascii: "%") {
                let firstIndex = utf8.index(after: index)
                guard firstIndex < utf8.endIndex else { return nil }
                let secondIndex = utf8.index(after: firstIndex)
                guard secondIndex < utf8.endIndex,
                    let high = hexValue(utf8[firstIndex]),
                    let low = hexValue(utf8[secondIndex])
                else { return nil }
                bytes.append((high << 4) | low)
                index = utf8.index(after: secondIndex)
            } else {
                bytes.append(byte)
                index = utf8.index(after: index)
            }
        }
        return String(validating: bytes, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    private static func manifestFirst(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.isExactly(Skill.manifestFileName) { return !rhs.isExactly(Skill.manifestFileName) }
        if rhs.isExactly(Skill.manifestFileName) { return false }
        return lhs != rhs ? lhs < rhs : lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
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
        let name = String(splitUTF8Path(relative[...]).last ?? relative[...])
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")), dot != utf8.startIndex else { return "text/plain" }
        return mimeTypes[String(name[utf8.index(after: dot)...]).lowercased()] ?? "application/octet-stream"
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
/// as `skill://acme` for `acme/billing/refunds`. When packages have nested
/// skill roots, the package with the longest matching root takes precedence
/// for overlapping paths and file/directory collisions, independent of listing
/// order, while non-overlapping files from enclosing packages remain
/// accessible. After ``add(_:)``,
/// ``remove(uri:)``, or ``replaceSkills(with:)``
/// changes the catalog, send a `ResourceListChangedNotification`, and declare
/// `[.resources(listChanged: true)]` when you create the server:
/// ``Server/serveSkills(from:listsInResources:)`` declares `resources` without it.
public actor InMemorySkillCatalog: SkillCatalog {
    /// Directory reads are answered.
    public nonisolated var supportsDirectoryRead: Bool { true }

    /// The registered skills, in listing order.
    public private(set) var skills: [SkillPackage] = []

    private struct IndexedFile: Sendable {
        let data: Data
        let mimeType: String
        let rootPrefix: String
    }

    private struct CatalogIndex: Sendable {
        let listedSkills: [SkillPackage]
        let bySkillURI: [ExactString: SkillPackage]
        let byFileURI: [ExactString: IndexedFile]
        let maxFileURIUTF8Count: Int
        let schemePrefixes: [String]
        let directories: [ExactString: [Resource]]
    }

    private let pageSize: Int
    private var listedSkills: [SkillPackage] = []
    private var bySkillURI: [ExactString: SkillPackage] = [:]
    private var byFileURI: [ExactString: IndexedFile] = [:]
    private var maxFileURIUTF8Count: Int = 0
    private var schemePrefixes: [String] = []
    private var directories: [ExactString: [Resource]] = [:]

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
        let indexed = Self.index(skills)
        self.skills = skills
        self.listedSkills = indexed.listedSkills
        self.bySkillURI = indexed.bySkillURI
        self.byFileURI = indexed.byFileURI
        self.maxFileURIUTF8Count = indexed.maxFileURIUTF8Count
        self.schemePrefixes = indexed.schemePrefixes
        self.directories = indexed.directories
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
        if let index = skills.firstIndex(where: { $0.skill.uri.isExactly(skill.skill.uri) }) {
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
        guard let index = skills.firstIndex(where: { $0.skill.uri.isExactly(uri) }) else {
            return false
        }
        skills.remove(at: index)
        applyIndex(Self.index(skills))
        return true
    }

    private func applyIndex(_ indexed: CatalogIndex) {
        listedSkills = indexed.listedSkills
        bySkillURI = indexed.bySkillURI
        byFileURI = indexed.byFileURI
        maxFileURIUTF8Count = indexed.maxFileURIUTF8Count
        schemePrefixes = indexed.schemePrefixes
        directories = indexed.directories
    }

    /// The last package of each skill URI, in the order of the last ones.
    private static func deduplicated(_ skills: [SkillPackage]) -> [SkillPackage] {
        var seen = Set<ExactString>()
        return skills.reversed().filter { seen.insert(ExactString($0.skill.uri)).inserted }.reversed()
    }

    /// Returns a page of the skills, in listing order.
    ///
    /// Packages whose manifest URI is shadowed as a directory by a deeper
    /// nested skill are omitted until the shadowing skill is removed.
    ///
    /// - Parameters:
    ///   - cursor: The offset cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `skills/list` request.
    /// - Returns: A page of skills and an optional cursor for the next page.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` is not a valid page offset.
    public func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result {
        let start = try offset(cursor, count: listedSkills.count)
        let end = start + min(pageSize, listedSkills.count - start)
        return ListSkills.Result(
            skills: listedSkills[start..<end].map(\.skill), nextCursor: end < listedSkills.count ? String(end) : nil)
    }

    /// Returns the entry of the skill whose `SKILL.md` is at `uri`, or `nil`.
    ///
    /// - Parameters:
    ///   - uri: The `SKILL.md` URI of the skill to look up.
    ///   - context: The context of the incoming `skills/get` request.
    /// - Returns: The matching ``Skill``, or `nil` when no skill has that URI.
    public func skill(uri: String, context: Server.HandlerContext) async -> Skill? {
        bySkillURI[ExactString(uri)]?.skill
    }

    /// Returns the contents of the skill file at `uri`, or `nil`.
    ///
    /// When packages have nested skill roots, the package with the longest
    /// matching root takes precedence for overlapping paths and file/directory
    /// collisions, independent of listing order, while non-overlapping files
    /// from enclosing packages remain accessible.
    ///
    /// - Parameters:
    ///   - uri: The URI of the resource to read.
    ///   - context: The context of the incoming `resources/read` request.
    /// - Returns: The file contents, or `nil` if no skill in this catalog owns `uri`.
    public func readResource(uri: String, context: Server.HandlerContext) async -> ReadResource.Result? {
        guard !byFileURI.isEmpty else { return nil }
        if uri.utf8.count <= maxFileURIUTF8Count, let entry = byFileURI[ExactString(uri)] {
            return ReadResource.Result(contents: [SkillPackage.contents(entry.data, uri: uri, mimeType: entry.mimeType)])
        }
        guard let canonical = Self.canonicalFileURI(
            uri, schemePrefixes: schemePrefixes, maxFileURIUTF8Count: maxFileURIUTF8Count),
            let entry = byFileURI[ExactString(canonical)],
            uri.utf8.starts(with: entry.rootPrefix.utf8)
        else {
            return nil
        }
        return ReadResource.Result(contents: [SkillPackage.contents(entry.data, uri: uri, mimeType: entry.mimeType)])
    }

    /// Returns a page of the children of the directory at `uri`, or `nil`.
    ///
    /// When packages have nested skill roots, the package with the longest
    /// matching root takes precedence for overlapping paths and file/directory
    /// collisions, independent of listing order, while non-overlapping files
    /// from enclosing packages remain accessible.
    ///
    /// - Parameters:
    ///   - uri: The directory URI to read.
    ///   - cursor: The offset cursor from a previous result, or `nil` for the first page.
    ///   - context: The context of the incoming `resources/directory/read` request.
    /// - Returns: A page of child resources, or `nil` if `uri` is not a directory in this catalog.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` is not a valid page offset.
    public func readDirectory(uri: String, cursor: String?, context: Server.HandlerContext) async throws -> ReadResourceDirectory.Result? {
        guard let children = directories[ExactString(uri)] else { return nil }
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

    private static func index(_ skills: [SkillPackage]) -> CatalogIndex {
        var bySkillURI: [ExactString: SkillPackage] = [:]
        var byFileURI: [ExactString: IndexedFile] = [:]
        var schemeSet: Set<ExactString> = []
        var children: [ExactString: [ExactString: Resource]] = [:]
        // Process shallowest roots first so more specific nested packages
        // take precedence over enclosing packages in both file and directory lookups.
        let ordered = skills
            .map { package in
                (package: package, base: SkillPackage.splitUTF8Path(package.path[...]).map(String.init))
            }
            .sorted { $0.base.count < $1.base.count }
        for (package, base) in ordered {
            bySkillURI[ExactString(package.skill.uri)] = package
            schemeSet.insert(ExactString(package.scheme))
            let rootPrefix = "\(package.scheme)://\(package.path)/"
            for (relative, data) in package.files {
                let mimeType = SkillPackage.mimeType(of: relative)
                let components = base + SkillPackage.splitUTF8Path(relative[...]).map(String.init)
                for depth in 1..<components.count {
                    let parent = ExactString(uri(package.scheme, components[..<depth]))
                    let name = components[depth]
                    let nameKey = ExactString(name)
                    let child = uri(package.scheme, components[...depth])
                    let childKey = ExactString(child)
                    if depth == components.count - 1 {
                        if children[parent]?[nameKey]?.mimeType == ReadResourceDirectory.directoryMIMEType {
                            var pending = [childKey]
                            while let directoryKey = pending.popLast() {
                                guard let entries = children.removeValue(forKey: directoryKey) else { continue }
                                for resource in entries.values {
                                    let entryKey = ExactString(resource.uri)
                                    if resource.mimeType == ReadResourceDirectory.directoryMIMEType {
                                        pending.append(entryKey)
                                    } else {
                                        byFileURI.removeValue(forKey: entryKey)
                                    }
                                }
                            }
                        }
                        byFileURI[childKey] = IndexedFile(data: data, mimeType: mimeType, rootPrefix: rootPrefix)
                        children[parent, default: [:]][nameKey] = Resource(
                            name: name, uri: child, mimeType: mimeType, size: data.count)
                    } else if children[parent]?[nameKey]?.mimeType != ReadResourceDirectory.directoryMIMEType {
                        byFileURI.removeValue(forKey: childKey)
                        bySkillURI.removeValue(forKey: childKey)
                        children[parent, default: [:]][nameKey] = Resource(
                            name: name, uri: child, mimeType: ReadResourceDirectory.directoryMIMEType)
                    }
                }
            }
        }
        let listedSkills = skills.filter { bySkillURI[ExactString($0.skill.uri)] != nil }
        let maxFileURIUTF8Count = byFileURI.keys.reduce(0) { max($0, $1.value.utf8.count) }
        let schemePrefixes = schemeSet.map { "\($0.value)://" }.sorted()
        let directories = children.mapValues { bucket in
            bucket.values.sorted { lhs, rhs in
                lhs.name != rhs.name
                    ? lhs.name < rhs.name
                    : lhs.uri.utf8.lexicographicallyPrecedes(rhs.uri.utf8)
            }
        }
        return CatalogIndex(
            listedSkills: listedSkills,
            bySkillURI: bySkillURI,
            byFileURI: byFileURI,
            maxFileURIUTF8Count: maxFileURIUTF8Count,
            schemePrefixes: schemePrefixes,
            directories: directories)
    }

    private static func canonicalFileURI(
        _ uri: String, schemePrefixes: [String], maxFileURIUTF8Count: Int
    ) -> String? {
        let utf8 = uri.utf8
        guard let matchedPrefix = schemePrefixes.first(where: { utf8.starts(with: $0.utf8) }) else {
            return nil
        }
        let prefixLength = matchedPrefix.utf8.count
        guard maxFileURIUTF8Count > prefixLength else { return nil }
        let remainderStart = utf8.index(utf8.startIndex, offsetBy: prefixLength)
        let remainder = uri[remainderStart...]
        let (maxRemainderUTF8Count, overflow) = (maxFileURIUTF8Count - prefixLength).multipliedReportingOverflow(by: 3)
        if !overflow, remainder.utf8.count > maxRemainderUTF8Count {
            return nil
        }
        // A remainder made solely of unreserved ASCII characters and `/` is
        // already in canonical form (or invalid with empty segments), so it
        // cannot match an entry that missed the direct lookup above.
        if remainder.utf8.allSatisfy({ SkillPackage.isUnreservedASCII($0) || $0 == UInt8(ascii: "/") }) {
            return nil
        }
        var canonical = matchedPrefix
        canonical.reserveCapacity(min(uri.utf8.count, maxFileURIUTF8Count))
        let remainderUTF8 = remainder.utf8
        var segmentStart = remainderUTF8.startIndex
        var index = segmentStart
        var segmentCount = 0
        while true {
            let atEnd = index == remainderUTF8.endIndex
            if atEnd || remainderUTF8[index] == UInt8(ascii: "/") {
                guard segmentStart < index else { return nil }
                let segment = uri[segmentStart..<index]
                guard let decoded = SkillPackage.percentDecoded(segment),
                    !decoded.utf8.contains(UInt8(ascii: "/"))
                else {
                    return nil
                }
                if segmentCount > 0 {
                    canonical.append("/")
                }
                canonical.append(SkillPackage.percentEncoded(decoded))
                if canonical.utf8.count > maxFileURIUTF8Count {
                    return nil
                }
                segmentCount += 1
                if atEnd { break }
                index = remainderUTF8.index(after: index)
                segmentStart = index
            } else {
                index = remainderUTF8.index(after: index)
            }
        }
        return segmentCount >= 2 ? canonical : nil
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
