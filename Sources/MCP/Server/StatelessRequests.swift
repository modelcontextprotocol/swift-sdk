/// How the server serves one request.
enum RequestEra: Sendable, Equatable {
    /// Part of an `initialize`-based connection (2025-11-25 and earlier).
    case handshake
    /// Self-contained request at 2026-07-28 or later, described by its `_meta`.
    case stateless(StatelessRequestInfo)
}

/// What a stateless request declares about its client in `_meta`.
struct StatelessRequestInfo: Sendable, Equatable {
    let protocolVersion: String
    let clientCapabilities: Client.Capabilities
    let clientInfo: Implementation?
    let logLevel: LogLevel?
}

enum StatelessRequests {
    /// Methods that do not exist at 2026-07-28 and later.
    static let removedMethods: Set<String> = [
        Initialize.name, Ping.name, SetLoggingLevel.name,
        SubscribeToResource.name, UnsubscribeFromResource.name,
        GetTaskPayload.name, ListTasks.name,
    ]

    /// Methods that exist only at 2026-07-28 and later.
    static let statelessOnlyMethods: Set<String> = [
        DiscoverServer.name, OpenSubscriptionStream.name, UpdateTask.name,
    ]

    /// Methods whose results carry SEP-2549 cache hints.
    static let cacheableMethods: Set<String> = [
        ListTools.name, ListPrompts.name, ListResources.name,
        ListResourceTemplates.name, ReadResource.name, DiscoverServer.name,
        ListSkills.name, GetSkill.name,
    ]

    /// Classifies a request by the protocol version in its `_meta`.
    ///
    /// A request without `io.modelcontextprotocol/protocolVersion` belongs to
    /// the handshake era, as does one that names a handshake revision in
    /// `served`. Any other version is served statelessly when it is in
    /// `served`; otherwise the request is rejected with -32022, before its
    /// other `_meta` members are checked.
    ///
    /// - Throws: ``MCPError/invalidParams(_:)`` for malformed `_meta`;
    ///   ``MCPError/unsupportedProtocolVersion(supported:requested:)``.
    static func classify(_ meta: Metadata?, served: [String]) throws -> RequestEra {
        guard let meta, let raw = meta[MetaKey.protocolVersion] else { return .handshake }
        guard let version = raw.stringValue, !version.isEmpty else {
            throw MCPError.invalidParams("Invalid _meta field \"\(MetaKey.protocolVersion)\"")
        }
        if Version.handshake.contains(version) {
            guard served.contains(version) else {
                throw MCPError.unsupportedProtocolVersion(supported: served, requested: version)
            }
            return .handshake
        }
        guard served.contains(version) else {
            throw MCPError.unsupportedProtocolVersion(supported: served, requested: version)
        }

        let capabilities: Client.Capabilities
        if let rawCaps = meta[MetaKey.clientCapabilities], case .object(let capFields) = rawCaps, capFields.isEmpty {
            capabilities = Client.Capabilities()
        } else if let decodedCaps = meta.clientCapabilities {
            capabilities = decodedCaps
        } else {
            throw MCPError.invalidParams(
                "Missing or invalid _meta field \"\(MetaKey.clientCapabilities)\"")
        }

        let clientInfo: Implementation?
        if let rawInfo = meta[MetaKey.clientInfo] {
            if let fast = Self.decodeSimpleImplementation(rawInfo) {
                clientInfo = fast
            } else if let decoded = meta.clientInfo {
                clientInfo = decoded
            } else {
                throw MCPError.invalidParams("Invalid _meta field \"\(MetaKey.clientInfo)\"")
            }
        } else {
            clientInfo = nil
        }

        return .stateless(
            StatelessRequestInfo(
                protocolVersion: version,
                clientCapabilities: capabilities,
                clientInfo: clientInfo,
                logLevel: meta.logLevel))
    }

    /// Fast path decoding an `Implementation` directly from a `Value.object` when no `icons`
    /// array is present, avoiding a `JSONEncoder` + `JSONDecoder` round-trip on every request.
    private static func decodeSimpleImplementation(_ value: Value) -> Implementation? {
        guard case .object(let fields) = value,
            let name = fields["name"]?.stringValue,
            let version = fields["version"]?.stringValue
        else { return nil }
        if let icons = fields["icons"], icons != .null {
            return nil
        }
        let title: String?
        if let v = fields["title"], v != .null {
            guard let s = v.stringValue else { return nil }
            title = s
        } else {
            title = nil
        }
        let description: String?
        if let v = fields["description"], v != .null {
            guard let s = v.stringValue else { return nil }
            description = s
        } else {
            description = nil
        }
        let websiteURL: String?
        if let v = fields["websiteUrl"], v != .null {
            guard let s = v.stringValue else { return nil }
            websiteURL = s
        } else {
            websiteURL = nil
        }
        return Implementation(
            name: name, version: version, title: title, description: description, websiteURL: websiteURL)
    }

    /// The -32602 answer to a request without
    /// `io.modelcontextprotocol/protocolVersion` on a server that serves no
    /// handshake revision, with the served versions in `data.supported`.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic#_meta
    static func missingProtocolVersion(served: [String]) -> MCPError {
        let detail = "params._meta[\"\(MetaKey.protocolVersion)\"] is required"
        return .serverError(
            code: .invalidParams, message: "Invalid params: \(detail)",
            data: ["detail": .string(detail), "supported": .array(served.map { .string($0) })])
    }

    /// Checks `_meta.progressToken`, in every revision: when present it
    /// must be a string or an integer.
    ///
    /// - Throws: ``MCPError/invalidParams(_:)`` for a token of another type,
    ///   including `null` and a fractional number.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress
    static func checkProgressToken(_ meta: Metadata?) throws {
        guard let meta, meta["progressToken"] != nil, meta.progressToken == nil else { return }
        throw MCPError.invalidParams("params._meta.progressToken must be a string or an integer")
    }

    /// Whether `capabilities` declare the feature a method belongs to.
    /// Methods outside the core features are always allowed.
    static func isDeclared(_ method: String, in capabilities: Server.Capabilities) -> Bool {
        ServerCapabilityFeature.statelessFeature(for: method)?.isDeclared(in: capabilities) ?? true
    }

    /// Adds the members every stateless result carries, unless the handler set them:
    /// `resultType`, `_meta.serverInfo` and, for cacheable methods, cache hints.
    static func annotate(
        _ result: Value,
        method: String,
        serverInfo: Implementation,
        serverInfoValue: Value? = nil,
        cacheHint: CacheHint
    ) -> Value {
        guard case .object(var object) = result else { return result }
        if object[ResultKeys.resultType] == nil {
            object[ResultKeys.resultType] = .string(ResultType.complete.rawValue)
        }
        var meta = object["_meta"]?.objectValue ?? [:]
        if meta[MetaKey.serverInfo] == nil, let info = serverInfoValue ?? (try? Value(encoding: serverInfo)) {
            meta[MetaKey.serverInfo] = info
            object["_meta"] = .object(meta)
        }
        if cacheableMethods.contains(method), object[ResultKeys.resultType] == "complete" {
            if object[ResultKeys.ttlMs] == nil {
                object[ResultKeys.ttlMs] = .int(cacheHint.timeToLive.wholeMilliseconds)
            }
            if object[ResultKeys.cacheScope] == nil {
                object[ResultKeys.cacheScope] = .string(cacheHint.scope.rawValue)
            }
        }
        return .object(object)
    }
}

/// Shared mapping between server protocol methods and their corresponding
/// ``Server/Capabilities`` entries, used by both ``StatelessRequests/isDeclared(_:in:)``
/// and ``Server``'s automatic capability derivation so the two cannot drift.
enum ServerCapabilityFeature: CaseIterable, Sendable {
    case tools
    case prompts
    case resources
    case resourceSubscription
    case completions
    case logging
    case skills
    case skillsDirectoryRead

    /// Every 2026-07-28 capability-gated method paired with the feature it requires.
    static let statelessGatedMethods: [(method: String, feature: Self)] = [
        (ListTools.name, .tools),
        (CallTool.name, .tools),
        (ListPrompts.name, .prompts),
        (GetPrompt.name, .prompts),
        (ListResources.name, .resources),
        (ListResourceTemplates.name, .resources),
        (ReadResource.name, .resources),
        (Complete.name, .completions),
        (ListSkills.name, .skills),
        (GetSkill.name, .skills),
        (ReadResourceDirectory.name, .skillsDirectoryRead),
    ]

    private static let statelessFeatureByMethod: [ExactString: Self] = Dictionary(
        uniqueKeysWithValues: statelessGatedMethods.map { (ExactString($0.method), $0.feature) }
    )

    /// The capability feature required for `method` at 2026-07-28, or `nil`
    /// when `method` is not capability-gated.
    static func statelessFeature(for method: String) -> Self? {
        statelessFeatureByMethod[ExactString(method)]
    }

    /// The capability feature derived when an application registers a handler
    /// for `method` via ``Server/setHandler(for:_:)``, or `nil` if none applies.
    static func derivedFeature(for method: String) -> Self? {
        if let stateless = statelessFeature(for: method) {
            return stateless
        }
        switch method {
        case SubscribeToResource.name:
            return .resourceSubscription
        case UnsubscribeFromResource.name:
            return .resources
        case SetLoggingLevel.name:
            return .logging
        default:
            return nil
        }
    }

    /// Whether `capabilities` declare this feature.
    func isDeclared(in capabilities: Server.Capabilities) -> Bool {
        switch self {
        case .tools:
            capabilities.tools != nil
        case .prompts:
            capabilities.prompts != nil
        case .resources:
            capabilities.resources != nil
        case .resourceSubscription:
            capabilities.resources?.subscribe == true
        case .completions:
            capabilities.completions != nil
        case .logging:
            capabilities.logging != nil
        case .skills:
            capabilities.skills != nil
        case .skillsDirectoryRead:
            capabilities.skills?.directoryRead == true
        }
    }

    /// Derives this feature into `capabilities` without downgrading existing flags.
    func apply(to capabilities: inout Server.Capabilities) {
        switch self {
        case .tools:
            capabilities.tools = capabilities.tools ?? .init()
        case .prompts:
            capabilities.prompts = capabilities.prompts ?? .init()
        case .resources:
            capabilities.resources = capabilities.resources ?? .init()
        case .resourceSubscription:
            capabilities.resources = .init(
                subscribe: true,
                listChanged: capabilities.resources?.listChanged ?? false
            )
        case .completions:
            capabilities.completions = capabilities.completions ?? .init()
        case .logging:
            capabilities.logging = capabilities.logging ?? .init()
        case .skills:
            capabilities.skills = capabilities.skills ?? .init()
            capabilities.resources = capabilities.resources ?? .init()
        case .skillsDirectoryRead:
            capabilities.skills = SkillsExtensionSettings(directoryRead: true)
            capabilities.resources = capabilities.resources ?? .init()
        }
    }
}

/// Default caching hints for results of cacheable methods (SEP-2549).
public struct CacheHint: Hashable, Codable, Sendable {
    /// How long the result may be reused. Negative values clamp to zero.
    public var timeToLive: Duration {
        didSet { timeToLive = max(.zero, timeToLive) }
    }
    /// Who may reuse the result.
    public var scope: CacheScope

    /// Creates a cache hint.
    ///
    /// - Parameters:
    ///   - timeToLive: See ``timeToLive``; negative values clamp to zero.
    ///   - scope: See ``scope``.
    public init(timeToLive: Duration, scope: CacheScope) {
        self.timeToLive = max(.zero, timeToLive)
        self.scope = scope
    }

    /// Immediately stale and private to the client.
    public static let uncached = CacheHint(timeToLive: .zero, scope: .private)

    // The keys of `Server.Configuration`'s saved form: they do not change
    // when a property is renamed.
    private enum CodingKeys: String, CodingKey {
        case timeToLive = "ttlMs"
        case scope
    }

    /// Decodes a saved hint. A negative `ttlMs` throws `DecodingError.dataCorrupted`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ms = try container.decode(Int.self, forKey: .timeToLive)
        guard ms >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .timeToLive, in: container, debugDescription: "ttlMs must not be negative")
        }
        timeToLive = Duration(wireMilliseconds: ms)
        scope = try container.decode(CacheScope.self, forKey: .scope)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timeToLive.wholeMilliseconds, forKey: .timeToLive)
        try container.encode(scope, forKey: .scope)
    }
}
