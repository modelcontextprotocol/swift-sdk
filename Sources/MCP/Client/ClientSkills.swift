import Crypto
import Foundation

// Skills on the client (SEP-2640): listing and retrieving entries, reading
// directories, and loading a skill with its content verified against the
// entry it was loaded under.

/// The error thrown when a skill's content is not what its entry promises,
/// or when the entry cannot be loaded.
///
/// Content that fails verification is never returned. A digest or size
/// mismatch can also mean the skill changed after the entry was fetched:
/// get the current entry with ``Client/getSkill(uri:)`` and load it again,
/// which also revokes any approval bound to the old entry.
public struct SkillVerificationError: Swift.Error, LocalizedError, Hashable, Sendable, CustomStringConvertible {
    /// Why verification failed.
    ///
    /// Open to new reasons in minor releases; a `switch` needs a `default`.
    public struct Reason: RawRepresentable, Hashable, Sendable, CustomStringConvertible,
        ExpressibleByStringLiteral
    {
        /// The reason's identifier.
        public let rawValue: String

        /// Creates a verification-error reason from its identifier.
        public init(rawValue: String) { self.rawValue = rawValue }

        /// Creates a verification-error reason from a string literal.
        public init(stringLiteral value: String) { self.rawValue = value }

        public var description: String { rawValue }

        /// Matches any ``SkillVerificationError`` whose ``SkillVerificationError/reason`` equals `reason`.
        public static func ~= (reason: Self, error: any Swift.Error) -> Bool {
            (error as? SkillVerificationError)?.reason == reason
        }

        /// The read has a different length than the entry's `size`.
        public static let sizeMismatch: Reason = "sizeMismatch"
        /// The read's SHA-256 is not the entry's `digest`.
        public static let digestMismatch: Reason = "digestMismatch"
        /// The `SKILL.md` frontmatter differs from the entry's, or cannot be parsed.
        public static let frontmatterMismatch: Reason = "frontmatterMismatch"
        /// The file is not listed in the entry's `resources`, or is outside the skill.
        public static let unlistedFile: Reason = "unlistedFile"
        /// The entry is not loadable: its `resources` is neither a manifest nor
        /// `dynamic`, its manifest does not list its `SKILL.md`, lists a file
        /// outside the skill's root, a negative size, an invalid digest, or a
        /// duplicate file URI, or its URI is not a `SKILL.md` below a skill path
        /// (a root with an empty, `.` or `..` segment, an encoded `/`, or an
        /// ASCII control character is not one).
        public static let invalidEntry: Reason = "invalidEntry"
        /// The entry's `resources` is `dynamic`, which offers no integrity, and
        /// ``Client/SkillLoadingOptions/allowsDynamic`` is off.
        public static let dynamicSkill: Reason = "dynamicSkill"
        /// The skill exceeds 512 files or 16 MiB.
        public static let tooLarge: Reason = "tooLarge"
        /// The read returned no content for the URI.
        public static let unreadable: Reason = "unreadable"
    }

    /// Why verification failed.
    public let reason: Reason
    /// The file or skill concerned.
    public let uri: String
    /// What happened.
    public let message: String

    /// Creates a skill verification error.
    ///
    /// - Parameters:
    ///   - reason: Why verification failed.
    ///   - uri: The URI of the file or skill concerned.
    ///   - message: A human-readable description of the failure.
    public init(_ reason: Reason, uri: String, message: String) {
        self.reason = reason
        self.uri = uri
        self.message = message
    }

    public var description: String { message }

    /// The message, for `localizedDescription`.
    public var errorDescription: String? { message }
}

extension Skill {
    /// A SHA-256 over the entry's files and digests, for binding an approval
    /// to the content approved: it changes when any file does. `nil` when
    /// `resources` is not a manifest.
    ///
    /// Entries are sorted lexicographically by the raw UTF-8 bytes of
    /// `(uri, digest)` and framed with big-endian 64-bit byte lengths before
    /// hashing. Values differ from those computed by 1.0.0; hosts that
    /// persisted fingerprints should request approval again.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of files in the manifest.
    public var manifestFingerprint: String? {
        guard case .manifest(let files) = resources else { return nil }
        let sorted = files.sorted { lhs, rhs in
            let uriOrder = Self.compareUTF8(lhs.uri, rhs.uri)
            if uriOrder != 0 { return uriOrder < 0 }
            return Self.compareUTF8(lhs.digest, rhs.digest) < 0
        }
        var hasher = SHA256()
        for file in sorted {
            Self.update(&hasher, lengthPrefixed: file.uri)
            Self.update(&hasher, lengthPrefixed: file.digest)
        }
        return SkillResource.formatDigest(hasher.finalize())
    }

    private static func compareUTF8(_ lhs: String, _ rhs: String) -> Int {
        var lhsIterator = lhs.utf8.makeIterator()
        var rhsIterator = rhs.utf8.makeIterator()
        while true {
            switch (lhsIterator.next(), rhsIterator.next()) {
            case (nil, nil): return 0
            case (nil, .some): return -1
            case (.some, nil): return 1
            case let (l?, r?) where l != r: return l < r ? -1 : 1
            case (.some, .some): continue
            }
        }
    }

    private static func update(_ hasher: inout SHA256, lengthPrefixed string: String) {
        var length = UInt64(string.utf8.count).bigEndian
        withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
        let hashed = string.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            if !buffer.isEmpty {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
            }
            return true
        }
        if hashed != true {
            let bytes = Array(string.utf8)
            if !bytes.isEmpty {
                bytes.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            }
        }
    }
}

/// The direct children of a directory within a loaded skill's manifest.
public struct SkillDirectoryContents: Hashable, Sendable {
    /// The files directly in the directory, in manifest order.
    public var files: [SkillResource]
    /// The names of the directory's direct subdirectories, sorted lexicographically.
    public var directories: [String]

    /// Creates directory contents from direct child files and subdirectory names.
    ///
    /// - Parameters:
    ///   - files: The files directly in the directory, in manifest order.
    ///   - directories: The names of the directory's direct subdirectories.
    public init(files: [SkillResource] = [], directories: [String] = []) {
        self.files = files
        self.directories = directories
    }
}

/// A skill loaded under an entry: its verified `SKILL.md`, and reads of its
/// other files, each fetched when asked for and verified against the entry.
///
/// Get one from ``Client/loadSkill(_:options:)``. Nothing beyond `SKILL.md`
/// is fetched until ``read(path:)``.
public actor LoadedSkill {
    /// The entry the skill was loaded under.
    public nonisolated let skill: Skill
    /// The text of `SKILL.md`, verified.
    public nonisolated let content: String
    /// The URI of the skill's root directory, which relative paths resolve against.
    public nonisolated let rootURI: String

    private let client: Client
    private let options: Client.SkillLoadingOptions
    /// Bytes read so far, for a dynamic skill's budget.
    private var bytesRead: Int

    init(skill: Skill, content: String, rootURI: String, client: Client, options: Client.SkillLoadingOptions, bytesRead: Int) {
        self.skill = skill
        self.content = content
        self.rootURI = rootURI
        self.client = client
        self.options = options
        self.bytesRead = bytesRead
    }

    /// The files the entry lists, or `nil` for a dynamic skill.
    public nonisolated var files: [SkillResource]? {
        if case .manifest(let files) = skill.resources { return files }
        return nil
    }

    /// Resolves `path`, relative to the skill's root (`references/FORMS.md`),
    /// to its resource URI.
    ///
    /// Returns the URI the entry lists for the file when it is listed in the
    /// manifest, or resolves the path against ``rootURI`` otherwise.
    ///
    /// - Parameter path: A path relative to the skill's root directory.
    /// - Returns: The resolved resource URI.
    /// - Throws: ``SkillVerificationError`` with
    ///   ``SkillVerificationError/Reason/unlistedFile`` when `path` escapes
    ///   the skill's root, names the root itself, or contains an ASCII control
    ///   character.
    public nonisolated func uri(of path: String) throws -> String {
        let components = try Self.components(of: path)
        guard !components.isEmpty else {
            throw SkillVerificationError(.unlistedFile, uri: path, message: "\(path) is not a file of the skill")
        }
        // Servers percent-encode differently: keep the manifest's spelling.
        if let listed = listed(components) { return listed.uri }
        return rootURI + "/" + components.map(SkillPackage.percentEncoded).joined(separator: "/")
    }

    /// The manifest entry whose URI decodes to `components` below the root.
    private nonisolated func listed(_ components: [String]) -> SkillResource? {
        files?.first { relativeComponents(of: $0.uri) == components }
    }

    /// The percent-decoded segments of `uri` below the root; `nil` outside it.
    private nonisolated func relativeComponents(of uri: String) -> [String]? {
        Client.relativeComponents(of: uri, root: rootURI)
    }

    /// The components of `path` below the root, after `.` and `..`; empty
    /// for the root itself.
    private static func components(of path: String) throws -> [String] {
        guard !Client.containsASCIIControl(path) else {
            throw SkillVerificationError(
                .unlistedFile, uri: path, message: "The path contains ASCII control characters")
        }
        var components: [String] = []
        for segment in path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true) {
            let component = path[segment.startIndex..<segment.endIndex]
            switch component {
            case ".": continue
            case "..":
                guard components.popLast() != nil else {
                    throw SkillVerificationError(.unlistedFile, uri: path, message: "\(path) leaves the skill")
                }
            default: components.append(String(component))
            }
        }
        return components
    }

    /// Reads the file at `path`, relative to the skill's root, and verifies
    /// it against the entry.
    ///
    /// - Parameter path: A path relative to the skill's root directory.
    /// - Returns: The verified bytes of the file.
    /// - Throws: ``SkillVerificationError`` when `path` escapes the skill,
    ///   names a file the entry does not list (without reading it), fails
    ///   verification, or exceeds ``Skill/maximumTotalByteCount`` for a
    ///   dynamic skill; or any ``MCPError``, transport, or cancellation error
    ///   from reading the resource.
    public func read(path: String) async throws -> Data {
        try await read(uri: uri(of: path))
    }

    /// Reads the file at `uri`, which must belong to the skill, and verifies
    /// it against the entry.
    ///
    /// - Parameter uri: The resource URI of the file to read.
    /// - Returns: The verified bytes of the file.
    /// - Throws: ``SkillVerificationError`` when `uri` is not listed in the
    ///   manifest (or is outside ``rootURI``, contains an invalid segment, or
    ///   contains an ASCII control character for a dynamic skill), fails size
    ///   or digest verification, exceeds ``Skill/maximumTotalByteCount`` for a
    ///   dynamic skill, or the entry has invalid resources; or any
    ///   ``MCPError``, transport, or cancellation error from reading the
    ///   resource.
    public func read(uri: String) async throws -> Data {
        switch skill.resources {
        case .manifest(let files):
            guard let file = files.first(where: { $0.uri == uri }) ?? relativeComponents(of: uri).flatMap(listed)
            else {
                let label = Client.containsASCIIControl(uri) ? "The requested URI" : uri
                throw SkillVerificationError(
                    .unlistedFile, uri: uri, message: "\(label) is not listed in the entry of \(skill.uri)")
            }
            return try await Client.fetchVerified(file, client: client)
        case .dynamic:
            guard Client.isInside(uri, root: rootURI) else {
                let label = Client.containsASCIIControl(uri) ? "The requested URI" : uri
                throw SkillVerificationError(
                    .unlistedFile, uri: uri, message: "\(label) is not a valid file URI below \(rootURI)")
            }
            let data = try await Client.fetch(uri, client: client)
            bytesRead += data.count
            if options.enforcesLimits, bytesRead > Skill.maximumTotalByteCount {
                throw SkillVerificationError(
                    .tooLarge, uri: skill.uri, message: "\(skill.uri) exceeds \(Skill.maximumTotalByteCount) bytes")
            }
            return data
        case .unknown:
            throw SkillVerificationError(.invalidEntry, uri: skill.uri, message: "\(skill.uri) has no valid resources")
        }
    }

    /// Lists the direct children of the directory at `path` from the skill's
    /// manifest.
    ///
    /// Pass an empty string, `.`, or `/` for the skill's root directory.
    /// Returns an empty listing for a dynamic skill.
    ///
    /// - Parameter path: A directory path relative to the skill's root.
    /// - Returns: The direct child files in manifest order and direct
    ///   subdirectory names sorted lexicographically.
    /// - Throws: ``SkillVerificationError`` with
    ///   ``SkillVerificationError/Reason/unlistedFile`` when `path` escapes
    ///   the skill's root or contains an ASCII control character (for manifest
    ///   skills).
    public nonisolated func contents(ofDirectory path: String = "") throws -> SkillDirectoryContents {
        guard let files else { return SkillDirectoryContents() }
        let components = try Self.components(of: path)
        var children: [SkillResource] = []
        var directories = Set<String>()
        for file in files {
            guard let rest = relativeComponents(of: file.uri), rest.count > components.count,
                rest.starts(with: components)
            else { continue }
            if rest.count == components.count + 1 {
                children.append(file)
            } else {
                directories.insert(rest[components.count])
            }
        }
        return SkillDirectoryContents(files: children, directories: directories.sorted())
    }
}

extension Client {
    /// How ``loadSkill(_:options:)`` treats a skill.
    public struct SkillLoadingOptions: Hashable, Sendable {
        /// Whether to load skills whose `resources` is `dynamic`, which have no
        /// digests so their content cannot be verified or bound to an approval.
        public var allowsDynamic: Bool
        /// Whether to also accept frontmatter that matches the entry when read
        /// as YAML 1.1, as from a server that used PyYAML (`yes` for `true`).
        public var acceptsYAML11Frontmatter: Bool
        /// Whether to refuse skills of more than 512 files or 16 MiB, which
        /// hosts need not accept.
        public var enforcesLimits: Bool

        /// Creates skill-loading options.
        ///
        /// - Parameters:
        ///   - allowsDynamic: Whether to allow skills with `dynamic` resources;
        ///     defaults to `false`.
        ///   - acceptsYAML11Frontmatter: Whether to also accept YAML 1.1
        ///     frontmatter; defaults to `false`.
        ///   - enforcesLimits: Whether to enforce the 512-file and 16 MiB size
        ///     limits; defaults to `true`.
        public init(allowsDynamic: Bool = false, acceptsYAML11Frontmatter: Bool = false, enforcesLimits: Bool = true) {
            self.allowsDynamic = allowsDynamic
            self.acceptsYAML11Frontmatter = acceptsYAML11Frontmatter
            self.enforcesLimits = enforcesLimits
        }

        /// The default skill-loading options: dynamic skills disallowed,
        /// strict YAML 1.2 frontmatter, and size and file-count limits enforced.
        public static let `default` = SkillLoadingOptions()
    }

    private func validateSkills(_ method: String, requiresDirectoryRead: Bool = false) throws {
        guard configuration.isStrict else { return }
        guard let capabilities = serverCapabilities else {
            throw MCPError.methodNotFound("Server capabilities not initialized")
        }
        guard let settings = capabilities.skills else {
            throw MCPError.methodNotFound("\(method): the server does not declare \(ExtensionID.skills)")
        }
        if requiresDirectoryRead, settings.directoryRead != true {
            throw MCPError.methodNotFound("\(method): the server does not declare directoryRead")
        }
    }

    /// Lists one page of the server's skills (`skills/list`).
    ///
    /// The listing may be empty or partial: a skill that is not listed can
    /// still be loaded by URI.
    ///
    /// - Parameter cursor: The pagination cursor from a previous result's
    ///   `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of skills and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode without sending
    ///   a request when the server does not declare the skills extension;
    ///   ``MCPError/notConnected`` when the client is not connected; or any
    ///   transport, cancellation, or server error.
    public func listSkills(cursor: String? = nil) async throws -> ListSkills.Result {
        try validateSkills(ListSkills.name)
        return try await perform(ListSkills.request(.init(cursor: cursor)))
    }

    /// Gets the entry of the skill whose `SKILL.md` is at `uri` (`skills/get`),
    /// listed or not.
    ///
    /// - Parameter uri: The URI of the skill's `SKILL.md`.
    /// - Returns: The ``GetSkill/Result`` carrying the ``Skill`` entry, cache
    ///   hints, and optional metadata.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode without sending
    ///   a request when the server does not declare the skills extension;
    ///   ``MCPError/invalidParams(_:)`` from the server when it serves no such
    ///   skill; ``MCPError/notConnected`` when the client is not connected; or
    ///   any transport, cancellation, or server error.
    public func getSkill(uri: String) async throws -> GetSkill.Result {
        try validateSkills(GetSkill.name)
        return try await perform(GetSkill.request(.init(uri: uri)))
    }

    /// Lists the direct children of a directory resource
    /// (`resources/directory/read`).
    ///
    /// - Parameters:
    ///   - uri: The URI of the directory resource to read.
    ///   - cursor: The pagination cursor from a previous result's
    ///     `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of directory entries and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode without sending
    ///   a request when the server does not declare the skills extension with
    ///   `directoryRead`; ``MCPError/notConnected`` when the client is not
    ///   connected; or any transport, cancellation, or server error.
    public func readResourceDirectory(uri: String, cursor: String? = nil) async throws
        -> ReadResourceDirectory.Result
    {
        try validateSkills(ReadResourceDirectory.name, requiresDirectoryRead: true)
        return try await perform(ReadResourceDirectory.request(.init(uri: uri, cursor: cursor)))
    }

    /// Gets the entry of the skill at `uri` and loads the skill under it.
    ///
    /// - Parameters:
    ///   - uri: The URI of the skill's `SKILL.md`.
    ///   - options: Options controlling how the skill is validated and loaded.
    /// - Returns: The verified ``LoadedSkill``.
    /// - Throws: Any error thrown by ``getSkill(uri:)`` or
    ///   ``loadSkill(_:options:)``, including ``MCPError/methodNotFound(_:)``
    ///   in strict mode when the server does not declare skills and
    ///   ``SkillVerificationError`` when verification fails.
    public func loadSkill(uri: String, options: SkillLoadingOptions = .default) async throws -> LoadedSkill {
        try await loadSkill(try await getSkill(uri: uri).skill, options: options)
    }

    /// Loads a skill under `skill`, an entry from ``listSkills(cursor:)`` or
    /// ``getSkill(uri:)``.
    ///
    /// Reads the skill's `SKILL.md`, and only that, and verifies it as
    /// SEP-2640 requires: its length against the entry's `size`, its SHA-256
    /// against the `digest`, then its YAML frontmatter, field by field,
    /// against the entry's `frontmatter`. Other files are read with
    /// ``LoadedSkill/read(path:)``, each verified when it is read.
    ///
    /// Loading is the host's skill-loading path: deciding whether the user
    /// approves the skill, and showing where it comes from, is the host's.
    ///
    /// - Parameters:
    ///   - skill: The skill entry to load and verify against.
    ///   - options: Options controlling how the skill is validated and loaded.
    /// - Returns: The verified ``LoadedSkill``.
    /// - Throws: ``SkillVerificationError`` when the entry cannot be loaded or
    ///   `SKILL.md` fails size, digest, or frontmatter verification; or any
    ///   ``MCPError``, transport, or cancellation error from reading `SKILL.md`.
    public func loadSkill(_ skill: Skill, options: SkillLoadingOptions = .default) async throws -> LoadedSkill {
        try await loadSkill(skill, options: options, frontmatterPool: SkillFrontmatter.parsingPool)
    }

    func loadSkill(
        _ skill: Skill,
        options: SkillLoadingOptions,
        frontmatterPool: SkillFrontmatter.ParsingWorkerPool
    ) async throws -> LoadedSkill {
        guard let rootURI = skill.rootURI, Self.isSkillRoot(rootURI) else {
            let label = Self.containsASCIIControl(skill.uri) ? "The skill URI" : skill.uri
            throw SkillVerificationError(
                .invalidEntry, uri: skill.uri, message: "\(label) is not the URI of a \(Skill.manifestFileName)")
        }
        let data: Data
        switch skill.resources {
        case .manifest(let files):
            // The sizes are the server's: checked one by one before they are added.
            if options.enforcesLimits, files.count > Skill.maximumResourceCount {
                throw SkillVerificationError(
                    .tooLarge, uri: skill.uri,
                    message: "\(skill.uri) has \(files.count) files; the limit is \(Skill.maximumResourceCount)")
            }
            var decodedPaths: [[String]] = []
            decodedPaths.reserveCapacity(min(files.count, Skill.maximumResourceCount))
            for file in files {
                if file.size < 0 {
                    let label = Self.containsASCIIControl(file.uri) ? "a file" : file.uri
                    throw SkillVerificationError(
                        .invalidEntry, uri: skill.uri,
                        message: "The entry of \(skill.uri) gives \(label) a negative size")
                }
                guard let components = Self.relativeComponents(of: file.uri, root: rootURI) else {
                    throw SkillVerificationError(
                        .invalidEntry, uri: skill.uri,
                        message: Self.containsASCIIControl(file.uri)
                            ? "The entry of \(skill.uri) lists a URI containing control characters"
                            : "The entry of \(skill.uri) lists \(file.uri), which is not a valid file URI below \(rootURI)")
                }
                decodedPaths.append(components)
            }
            if options.enforcesLimits {
                var total = 0
                for file in files {
                    let (sum, overflow) = total.addingReportingOverflow(file.size)
                    guard !overflow, sum <= Skill.maximumTotalByteCount else {
                        throw SkillVerificationError(
                            .tooLarge, uri: skill.uri,
                            message: "\(skill.uri) has more than \(Skill.maximumTotalByteCount) bytes")
                    }
                    total = sum
                }
            }
            var seenPaths = Set<[String]>()
            var manifest: SkillResource?
            for (file, components) in zip(files, decodedPaths) {
                guard SkillResource.isValidDigest(file.digest) else {
                    throw SkillVerificationError(
                        .invalidEntry, uri: skill.uri,
                        message: "The entry of \(skill.uri) gives \(file.uri) an invalid digest")
                }
                guard seenPaths.insert(components).inserted else {
                    throw SkillVerificationError(
                        .invalidEntry, uri: skill.uri,
                        message: "The entry of \(skill.uri) lists \(file.uri) more than once")
                }
                if file.uri.isExactly(skill.uri) {
                    manifest = file
                }
            }
            guard let manifest else {
                throw SkillVerificationError(
                    .invalidEntry, uri: skill.uri, message: "The entry of \(skill.uri) does not list it")
            }
            data = try await Self.fetchVerified(manifest, client: self)
        case .dynamic:
            guard options.allowsDynamic else {
                throw SkillVerificationError(
                    .dynamicSkill, uri: skill.uri, message: "\(skill.uri) is dynamic: its content cannot be verified")
            }
            data = try await Self.fetch(skill.uri, client: self)
            if options.enforcesLimits, data.count > Skill.maximumTotalByteCount {
                throw SkillVerificationError(
                    .tooLarge, uri: skill.uri, message: "\(skill.uri) exceeds \(Skill.maximumTotalByteCount) bytes")
            }
        case .unknown:
            throw SkillVerificationError(.invalidEntry, uri: skill.uri, message: "\(skill.uri) has no valid resources")
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw SkillVerificationError(.frontmatterMismatch, uri: skill.uri, message: "\(skill.uri) is not UTF-8")
        }
        try await Self.verifyFrontmatter(of: content, against: skill, options: options, pool: frontmatterPool)
        return LoadedSkill(
            skill: skill, content: content, rootURI: rootURI, client: self, options: options, bytesRead: data.count)
    }

    /// Parses off the client's executor on the bounded frontmatter worker pool,
    /// suspending without blocking the caller.
    static func verifyFrontmatter(
        of document: String,
        against skill: Skill,
        options: SkillLoadingOptions,
        pool: SkillFrontmatter.ParsingWorkerPool = SkillFrontmatter.parsingPool
    ) async throws {
        try await verifyFrontmatter(of: document, against: skill, options: options) { document, schema in
            try await SkillFrontmatter.parse(document: document, schema: schema, pool: pool)
        }
    }

    static func verifyFrontmatter(
        of document: String,
        against skill: Skill,
        options: SkillLoadingOptions,
        parse: (String, SkillFrontmatter.Schema) async throws -> [String: Value]
    ) async throws {
        func matchesYAML11() async throws -> Bool {
            guard options.acceptsYAML11Frontmatter else { return false }
            do {
                let legacy = try await parse(document, .yaml11)
                return SkillFrontmatter.matches(legacy, skill.frontmatter)
            } catch is SkillFrontmatter.Failure {
                return false
            }
        }

        let core: [String: Value]
        do {
            core = try await parse(document, .core)
        } catch let error as SkillFrontmatter.Failure {
            if try await matchesYAML11() { return }
            throw SkillVerificationError(.frontmatterMismatch, uri: skill.uri, message: "\(skill.uri): \(error)")
        }
        if SkillFrontmatter.matches(core, skill.frontmatter) { return }
        if try await matchesYAML11() { return }
        let fields = Set(core.keys).union(skill.frontmatter.keys).sorted().filter { key in
            !SkillFrontmatter.equivalent(core[key] ?? .null, skill.frontmatter[key] ?? .null)
                || (core[key] == nil) != (skill.frontmatter[key] == nil)
        }
        throw SkillVerificationError(
            .frontmatterMismatch, uri: skill.uri,
            message: "The frontmatter of \(skill.uri) differs from its entry: \(fields.joined(separator: ", "))")
    }

    static func containsASCIIControl(_ string: some StringProtocol) -> Bool {
        string.utf8.contains { $0 < 0x20 || $0 == 0x7F }
    }

    /// The percent-decoded segments of `uri` below `root`, or `nil` when `uri`
    /// does not start with `root/` or any segment is empty, fails to decode,
    /// contains `/` or an ASCII control character, or decodes to `.` or `..`.
    static func relativeComponents(of uri: String, root: String) -> [String]? {
        guard !containsASCIIControl(uri) else { return nil }
        let uriUTF8 = uri.utf8
        let rootUTF8 = root.utf8
        guard uriUTF8.starts(with: rootUTF8),
            let slashIndex = uriUTF8.index(uriUTF8.startIndex, offsetBy: rootUTF8.count, limitedBy: uriUTF8.endIndex),
            slashIndex < uriUTF8.endIndex,
            uriUTF8[slashIndex] == UInt8(ascii: "/")
        else { return nil }
        let afterSlash = uriUTF8.index(after: slashIndex)
        guard afterSlash < uriUTF8.endIndex else { return nil }
        var components: [String] = []
        for segment in uriUTF8[afterSlash...].split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false) {
            guard !segment.isEmpty,
                let decoded = SkillPackage.percentDecoded(uri[segment.startIndex..<segment.endIndex])
            else { return nil }
            guard !containsASCIIControl(decoded),
                !decoded.utf8.contains(UInt8(ascii: "/")),
                !decoded.isExactly("."), !decoded.isExactly("..")
            else { return nil }
            components.append(decoded)
        }
        return components
    }

    /// Whether `uri` names something below `root`: it starts with the root
    /// and a `/`, contains no ASCII control characters, and every segment after
    /// it is non-empty and percent-decodes to a name other than `.` or `..`
    /// without a `/` or ASCII control character.
    static func isInside(_ uri: String, root: String) -> Bool {
        relativeComponents(of: uri, root: root) != nil
    }

    /// Whether `root` is a scheme, `://` and a skill path whose segments
    /// ``isInside(_:root:)`` accepts.
    static func isSkillRoot(_ root: String) -> Bool {
        guard let separator = root.range(of: "://"), separator.lowerBound > root.startIndex else { return false }
        return isInside(root, root: String(root[..<separator.lowerBound]) + ":/")
    }

    /// The bytes of `file`, after its size, then its digest, match the entry.
    static func fetchVerified(_ file: SkillResource, client: Client) async throws -> Data {
        let data = try await fetch(file.uri, client: client)
        guard data.count == file.size else {
            throw SkillVerificationError(
                .sizeMismatch, uri: file.uri, message: "\(file.uri) is \(data.count) bytes; the entry says \(file.size)")
        }
        guard SkillResource.digest(of: data) == file.digest else {
            throw SkillVerificationError(
                .digestMismatch, uri: file.uri, message: "\(file.uri) does not match the digest of its entry")
        }
        return data
    }

    /// The bytes of the resource at `uri`: its text as UTF-8, or its blob.
    static func fetch(_ uri: String, client: Client) async throws -> Data {
        let result = try await client.readResource(uri: uri)
        guard let content = result.contents.first(where: { $0.uri == uri }) ?? result.contents.first else {
            throw SkillVerificationError(.unreadable, uri: uri, message: "\(uri) returned no content")
        }
        switch content.body {
        case .text(let text): return Data(text.utf8)
        case .blob(let data): return data
        }
    }
}
