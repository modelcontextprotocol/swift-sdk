/// Clients at protocol 2026-07-28 and later send `server/discover` to learn the
/// protocol versions, capabilities and instructions of a server. It replaces
/// the `initialize` handshake and creates no session.
public enum DiscoverServer: Method {
    public static let name = "server/discover"

    /// The parameters of `server/discover`.
    public typealias Parameters = Empty

    /// The result of `server/discover`.
    public struct Result: Hashable, Codable, Sendable, CacheableResult {
        /// The protocol versions the server serves, newest first.
        public var supportedVersions: [String]
        /// The capabilities the server honors.
        public var capabilities: Server.Capabilities
        /// How to use the server, for inclusion in a model prompt.
        public var instructions: String?
        /// Result metadata; carries `io.modelcontextprotocol/serverInfo`.
        public var meta: Metadata?
        /// How long the result may be reused (SEP-2549).
        public var timeToLive: Duration?
        /// Who may reuse the result (SEP-2549).
        public var cacheScope: CacheScope?

        /// Creates a discovery result.
        ///
        /// - Parameters:
        ///   - supportedVersions: See ``supportedVersions``.
        ///   - capabilities: See ``capabilities``.
        ///   - instructions: See ``instructions``.
        ///   - meta: See ``meta``.
        ///   - timeToLive: See ``timeToLive``.
        ///   - cacheScope: See ``cacheScope``.
        public init(
            supportedVersions: [String],
            capabilities: Server.Capabilities,
            instructions: String? = nil,
            meta: Metadata? = nil,
            timeToLive: Duration? = nil,
            cacheScope: CacheScope? = nil
        ) {
            self.supportedVersions = supportedVersions
            self.capabilities = capabilities
            self.instructions = instructions
            self.meta = meta
            self.timeToLive = timeToLive
            self.cacheScope = cacheScope
        }

        private enum CodingKeys: String, CodingKey {
            case supportedVersions, capabilities, instructions, cacheScope
            case meta = "_meta"
            case timeToLive = "ttlMs"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            supportedVersions = try container.decode([String].self, forKey: .supportedVersions)
            capabilities = try container.decode(Server.Capabilities.self, forKey: .capabilities)
            instructions = try container.decodeIfPresent(String.self, forKey: .instructions)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            timeToLive = container.decodeDuration(forKey: .timeToLive)
            cacheScope = container.decodeCacheScope(forKey: .cacheScope)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(supportedVersions, forKey: .supportedVersions)
            try container.encode(capabilities, forKey: .capabilities)
            try container.encodeIfPresent(instructions, forKey: .instructions)
            try container.encodeIfPresent(meta, forKey: .meta)
            try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
            try container.encodeIfPresent(cacheScope, forKey: .cacheScope)
        }

        /// The server that produced the result, from `_meta`.
        ///
        /// - Complexity: Decodes ``Implementation`` from ``meta`` through JSON on each read.
        public var serverInfo: Implementation? { meta?.serverInfo }
    }
}

extension DiscoverServer.Result: CacheableStatelessResult {}
