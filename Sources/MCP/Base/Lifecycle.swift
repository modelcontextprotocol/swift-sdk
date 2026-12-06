/// The initialization phase MUST be the first interaction between client and server.
/// During this phase, the client and server:
/// - Establish protocol version compatibility
/// - Exchange and negotiate capabilities
/// - Share implementation details
///
/// `initialize` exists only in the handshake revisions (``Version/handshake``). 2026-07-28 removes
/// it ([SEP-2575](https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575)): each
/// request carries its protocol version and client capabilities in `_meta`, and `server/discover`
/// advertises what the server supports. A server that serves stateless requests answers a stateless
/// `initialize` with -32601 (method not found). A client in ``Client/ProtocolMode/automatic`` mode
/// sends `server/discover` first and falls back to `initialize` on the signals that mode lists.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#initialization
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/changelog
public enum Initialize: Method {
    public static let name: String = "initialize"

    /// The parameters of `initialize`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The protocol revision the client requests.
        public var protocolVersion: String
        /// The capabilities the client supports.
        public var capabilities: Client.Capabilities
        /// The name and version of the client implementation.
        public var clientInfo: Implementation

        /// Creates `initialize` parameters.
        ///
        /// `protocolVersion` defaults to ``Version/latestHandshake``.
        ///
        /// - Parameters:
        ///   - capabilities: See ``capabilities``.
        ///   - clientInfo: See ``clientInfo``.
        ///   - protocolVersion: See ``protocolVersion``.
        public init(
            capabilities: Client.Capabilities,
            clientInfo: Implementation,
            protocolVersion: String = Version.latestHandshake
        ) {
            self.capabilities = capabilities
            self.clientInfo = clientInfo
            self.protocolVersion = protocolVersion
        }

        /// Replaced by ``init(capabilities:clientInfo:protocolVersion:)``.
        @available(*, unavailable, message: "Pass protocolVersion: last")
        public init(
            protocolVersion: String = Version.latestHandshake,
            capabilities: Client.Capabilities,
            clientInfo: Implementation
        ) { fatalError() }

        private enum CodingKeys: String, CodingKey {
            case protocolVersion, capabilities, clientInfo
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolVersion =
                try container.decodeIfPresent(String.self, forKey: .protocolVersion)
                ?? Version.latestHandshake
            capabilities =
                try container.decodeIfPresent(Client.Capabilities.self, forKey: .capabilities)
                ?? .init()
            clientInfo =
                try container.decodeIfPresent(Implementation.self, forKey: .clientInfo)
                ?? .init(name: "unknown", version: "0.0.0")
        }
    }

    /// The result of `initialize`.
    public struct Result: Hashable, Codable, Sendable {
        /// The protocol revision the server chose for the session.
        public var protocolVersion: String
        /// The capabilities the server supports.
        public var capabilities: Server.Capabilities
        /// The name and version of the server implementation.
        public var serverInfo: Implementation
        /// How to use the server, for inclusion in a model prompt.
        public var instructions: String?
        /// Result metadata.
        public var meta: Metadata?

        /// Renamed to ``meta``.
        @available(*, unavailable, renamed: "meta")
        public var _meta: Metadata? {
            get { fatalError() }
            set { fatalError() }
        }

        /// Creates an `initialize` result.
        ///
        /// - Parameters:
        ///   - protocolVersion: See ``protocolVersion``.
        ///   - capabilities: See ``capabilities``.
        ///   - serverInfo: See ``serverInfo``.
        ///   - instructions: See ``instructions``.
        ///   - meta: See ``meta``.
        public init(
            protocolVersion: String,
            capabilities: Server.Capabilities,
            serverInfo: Implementation,
            instructions: String? = nil,
            meta: Metadata? = nil
        ) {
            self.protocolVersion = protocolVersion
            self.capabilities = capabilities
            self.serverInfo = serverInfo
            self.instructions = instructions
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case protocolVersion, capabilities, serverInfo, instructions
            case meta = "_meta"
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(protocolVersion, forKey: .protocolVersion)
            try container.encode(capabilities, forKey: .capabilities)
            try container.encode(serverInfo, forKey: .serverInfo)
            try container.encodeIfPresent(instructions, forKey: .instructions)
            try container.encodeIfPresent(meta, forKey: .meta)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolVersion = try container.decode(String.self, forKey: .protocolVersion)
            capabilities = try container.decode(Server.Capabilities.self, forKey: .capabilities)
            serverInfo = try container.decode(Implementation.self, forKey: .serverInfo)
            instructions = try container.decodeIfPresent(String.self, forKey: .instructions)
            meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
        }
    }
}

/// After successful initialization, the client MUST send an initialized notification to indicate it is ready to begin normal operations.
///
/// Like ``Initialize``, `notifications/initialized` exists only in the handshake revisions;
/// 2026-07-28 removes it
/// ([SEP-2575](https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575)). A client
/// sends it only after an `initialize` exchange.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#initialization
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/changelog
public enum InitializedNotification: Notification {
    public static let name: String = "notifications/initialized"
}
