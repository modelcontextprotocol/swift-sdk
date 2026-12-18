import Crypto
import Foundation

// The skills extension (SEP-2640): skills served as resources, enumerated by
// `skills/list`, retrieved by `skills/get`, and navigated by
// `resources/directory/read`.

extension ExtensionID {
    /// The skills extension (SEP-2640).
    public static let skills = "io.modelcontextprotocol/skills"
}

/// The settings of the skills extension in a server's
/// `capabilities.extensions`.
public struct SkillsExtensionSettings: Hashable, Codable, Sendable {
    /// Whether the server implements `resources/directory/read`.
    public var directoryRead: Bool?

    /// Creates the settings.
    ///
    /// - Parameter directoryRead: See ``directoryRead``.
    public init(directoryRead: Bool? = nil) {
        self.directoryRead = directoryRead
    }

    /// Skills extension settings with no optional flags declared.
    public static let enabled = SkillsExtensionSettings()

    /// Creates skills extension settings with the given `directoryRead` flag.
    ///
    /// - Parameter directoryRead: Whether the server implements
    ///   `resources/directory/read`.
    /// - Returns: Settings declaring the skills extension with `directoryRead`.
    public static func enabled(directoryRead: Bool) -> SkillsExtensionSettings {
        SkillsExtensionSettings(directoryRead: directoryRead)
    }

    /// Creates settings from a capabilities `extensions` dictionary, or returns
    /// `nil` when it does not declare the extension with an object.
    ///
    /// - Parameter extensions: The capabilities `extensions` dictionary to read from.
    public init?(extensions: [String: Value]?) {
        guard let value = extensions?[ExtensionID.skills]?.objectValue else { return nil }
        directoryRead = value["directoryRead"]?.boolValue
    }

    /// The settings as the value of `extensions[ExtensionID.skills]`.
    var value: Value {
        directoryRead.map { ["directoryRead": .bool($0)] } ?? [:]
    }
}

/// A skill entry: a skill's frontmatter and its files, as `skills/list` and
/// `skills/get` return them.
public struct Skill: Hashable, Codable, Sendable {
    /// The URI of the skill's `SKILL.md`, such as
    /// `skill://pdf-processing/SKILL.md`.
    public var uri: String
    /// The YAML frontmatter of the `SKILL.md`, rendered as JSON. It has at
    /// least `name` and `description`.
    public var frontmatter: [String: Value]
    /// The skill's files.
    public var resources: Resources
    /// Metadata of the entry.
    public var meta: Metadata?

    /// Creates a skill entry.
    ///
    /// - Parameters:
    ///   - uri: See ``uri``.
    ///   - frontmatter: See ``frontmatter``.
    ///   - resources: See ``resources``.
    ///   - meta: See ``meta``.
    public init(
        uri: String, frontmatter: [String: Value], resources: Resources, meta: Metadata? = nil
    ) {
        self.uri = uri
        self.frontmatter = frontmatter
        self.resources = resources
        self.meta = meta
    }

    /// The skill's name, from its frontmatter.
    public var name: String? { frontmatter["name"]?.stringValue }
    /// The skill's description, from its frontmatter.
    public var description: String? { frontmatter["description"]?.stringValue }

    /// The URI of the skill's root directory: ``uri`` without `/SKILL.md`.
    public var rootURI: String? {
        uri.hasSuffix("/" + Skill.manifestFileName) ? String(uri.dropLast(Skill.manifestFileName.count + 1)) : nil
    }

    /// `SKILL.md`, the file every skill has at its root.
    public static let manifestFileName = "SKILL.md"

    /// The most files a host must accept in one skill, `SKILL.md` included.
    public static let maximumResourceCount = 512
    /// The most bytes a host must accept in one skill: 16 MiB.
    public static let maximumTotalByteCount = 16 * 1024 * 1024

    /// The files of a skill.
    ///
    /// No other case is added in 1.x: a form from a later revision of the
    /// extension is ``unknown(_:)``.
    public enum Resources: Hashable, Sendable {
        /// Every file of the skill, `SKILL.md` included, each once, with its
        /// digest and size.
        case manifest([SkillResource])
        /// The skill's content is generated; it has no digests to verify.
        case dynamic
        /// A value that is neither: an invalid entry, or a form from a later
        /// revision of the extension. A host does not load it. Kept so that
        /// one such entry does not fail a listing.
        case unknown(Value)
    }

    private enum CodingKeys: String, CodingKey {
        case uri, frontmatter, resources
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uri = try container.decode(String.self, forKey: .uri)
        frontmatter = try container.decode([String: Value].self, forKey: .frontmatter)
        if let manifest = try? container.decode([SkillResource].self, forKey: .resources) {
            resources = .manifest(manifest)
        } else if let value = try container.decodeIfPresent(Value.self, forKey: .resources) {
            resources = value == "dynamic" ? .dynamic : .unknown(value)
        } else {
            resources = .unknown(.null)
        }
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uri, forKey: .uri)
        try container.encode(frontmatter, forKey: .frontmatter)
        switch resources {
        case .manifest(let files): try container.encode(files, forKey: .resources)
        case .dynamic: try container.encode("dynamic", forKey: .resources)
        case .unknown(.null): break
        case .unknown(let value): try container.encode(value, forKey: .resources)
        }
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

/// A file of a skill: its URI, the SHA-256 digest and the length of its
/// bytes.
public struct SkillResource: Hashable, Codable, Sendable {
    /// The file's resource URI.
    public var uri: String
    /// `sha256:` and 64 lowercase hexadecimal digits.
    public var digest: String
    /// The length of the file's bytes.
    public var size: Int

    /// Creates a file entry.
    ///
    /// - Parameters:
    ///   - uri: See ``uri``.
    ///   - digest: See ``digest``.
    ///   - size: See ``size``.
    public init(uri: String, digest: String, size: Int) {
        self.uri = uri
        self.digest = digest
        self.size = size
    }

    /// Creates a file entry for `data` at `uri`, computing its SHA-256 digest
    /// and byte count.
    ///
    /// - Parameters:
    ///   - uri: See ``uri``.
    ///   - data: The raw file bytes used to compute ``digest`` and ``size``.
    public init(uri: String, data: Data) {
        self.init(uri: uri, digest: Self.digest(of: data), size: data.count)
    }

    /// Computes the digest of `data` as `sha256:` followed by its SHA-256 hash
    /// in lowercase hexadecimal.
    ///
    /// - Parameter data: The bytes to hash.
    /// - Returns: A digest string formatted as `sha256:<64 hex digits>`.
    public static func digest(of data: Data) -> String {
        formatDigest(SHA256.hash(data: data))
    }

    private static let digestPrefix = "sha256:"
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// Formats a SHA-256 digest as `sha256:` followed by 64 lowercase ASCII hex digits.
    static func formatDigest(_ digest: SHA256Digest) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digestPrefix.utf8.count + 64)
        bytes.append(contentsOf: digestPrefix.utf8)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Whether `digest` is `sha256:` followed by 64 lowercase ASCII hexadecimal digits.
    static func isValidDigest(_ digest: String) -> Bool {
        let utf8 = digest.utf8
        let prefix = digestPrefix.utf8
        guard utf8.count == prefix.count + 64, utf8.starts(with: prefix) else { return false }
        return utf8.dropFirst(prefix.count).allSatisfy { byte in
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
        }
    }
}

// MARK: - Methods

/// Lists the skills a server serves (`skills/list`). The listing may be
/// empty or partial: skills can be served without being listed.
public enum ListSkills: Method {
    public static let name = "skills/list"

    /// The parameters of `skills/list`.
    public struct Parameters: NotRequired, Hashable, Codable, Sendable {
        /// The cursor from the `nextCursor` of a previous result, or `nil` for the first page.
        public var cursor: String?

        /// Creates the parameters of a request for the first page.
        public init() {}

        /// Creates the parameters of a request for the page at `cursor`.
        ///
        /// - Parameter cursor: See ``cursor``.
        public init(cursor: String?) {
            self.cursor = cursor
        }
    }

    /// The result of `skills/list`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The skills on this page. A skill's entry is never split across pages.
        public var skills: [Skill]
        /// The cursor of the next page, or `nil` on the last page.
        public var nextCursor: String?
        /// Metadata of the result.
        public var meta: Metadata?
        /// How long the result may be reused (SEP-2549).
        public var timeToLive: Duration?
        /// Who may reuse the result (SEP-2549).
        public var cacheScope: CacheScope?

        /// Creates the result of a `skills/list` request.
        ///
        /// - Parameters:
        ///   - skills: See ``skills``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            skills: [Skill], nextCursor: String? = nil, meta: Metadata? = nil, timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.skills = skills
            self.nextCursor = nextCursor
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        private enum CodingKeys: String, CodingKey {
            case skills, nextCursor, cacheScope
            case meta = "_meta"
            case timeToLive = "ttlMs"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            skills = try container.decode([Skill].self, forKey: .skills)
            nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(skills, forKey: .skills)
            try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }
    }
}

/// Returns the entry of one skill, listed or not (`skills/get`). A URI that
/// is not a skill the server serves is -32602.
public enum GetSkill: Method {
    public static let name = "skills/get"

    /// The parameters of `skills/get`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The URI of the skill's `SKILL.md`.
        public var uri: String

        /// Creates the parameters of a `skills/get` request.
        ///
        /// - Parameter uri: See ``uri``.
        public init(uri: String) {
            self.uri = uri
        }
    }

    /// The result of `skills/get`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The skill's entry.
        public var skill: Skill
        /// Metadata of the result.
        public var meta: Metadata?
        /// How long the result may be reused (SEP-2549).
        public var timeToLive: Duration?
        /// Who may reuse the result (SEP-2549).
        public var cacheScope: CacheScope?

        /// Creates the result of a `skills/get` request.
        ///
        /// - Parameters:
        ///   - skill: See ``skill``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(skill: Skill, meta: Metadata? = nil, timeToLive: Duration? = nil, cacheScope: CacheScope? = nil) {
            self.skill = skill
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        private enum CodingKeys: String, CodingKey {
            case skill, cacheScope
            case meta = "_meta"
            case timeToLive = "ttlMs"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            skill = try container.decode(Skill.self, forKey: .skill)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(skill, forKey: .skill)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }
    }
}

/// Lists the direct children of a directory resource
/// (`resources/directory/read`), for a server whose skills extension
/// declares `directoryRead`. A URI that is not a directory is -32602.
public enum ReadResourceDirectory: Method {
    public static let name = "resources/directory/read"

    /// The MIME type of a directory resource.
    public static let directoryMIMEType = "inode/directory"

    /// The parameters of `resources/directory/read`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The directory's URI, without a trailing slash.
        public var uri: String
        /// The cursor from the `nextCursor` of a previous result, or `nil` for the first page.
        public var cursor: String?

        /// Creates the parameters of a `resources/directory/read` request.
        ///
        /// - Parameters:
        ///   - uri: See ``uri``.
        ///   - cursor: See ``cursor``.
        public init(uri: String, cursor: String? = nil) {
            self.uri = uri
            self.cursor = cursor
        }
    }

    /// The result of `resources/directory/read`.
    public struct Result: Hashable, Codable, Sendable {
        /// The directory's children on this page: files, and subdirectories
        /// with the MIME type ``ReadResourceDirectory/directoryMIMEType``.
        public var resources: [Resource]
        /// The cursor of the next page, or `nil` on the last page.
        public var nextCursor: String?
        /// Metadata of the result.
        public var meta: Metadata?

        /// Creates the result of a `resources/directory/read` request.
        ///
        /// - Parameters:
        ///   - resources: See ``resources``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        public init(resources: [Resource], nextCursor: String? = nil, meta: Metadata? = nil) {
            self.resources = resources
            self.nextCursor = nextCursor
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case resources, nextCursor
            case meta = "_meta"
        }
    }
}

extension ListSkills.Parameters: PlainObjectMetaParameters {}
extension ListSkills.Result: CacheableStatelessResult {}

extension GetSkill.Parameters: PlainObjectMetaParameters {}
extension GetSkill.Result: CacheableStatelessResult {}

extension ReadResourceDirectory.Parameters: PlainObjectMetaParameters {}
extension ReadResourceDirectory.Result: SimpleStatelessResult {}
