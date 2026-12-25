import Logging

import struct Foundation.Data
import struct Foundation.Date
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import struct Foundation.URL

/// Model Context Protocol server
public actor Server {
    /// The server configuration
    public struct Configuration: Hashable, Codable, Sendable {
        /// The default configuration.
        public static let `default` = Configuration(isStrict: false)

        /// The strict configuration.
        public static let strict = Configuration(isStrict: true)

        /// When strict mode is enabled, the server:
        /// - Requires handshake-era clients to send an initialize request before
        ///   any other requests
        /// - Rejects requests from uninitialized handshake-era clients with a
        ///   protocol error
        ///
        /// Stateless requests (2026-07-28 and later) carry their client's
        /// capabilities and are never initialized; strict mode does not gate
        /// them. To gate clients, pass an `admissionCheck` to ``Server/init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)``.
        ///
        /// While the MCP specification requires clients to initialize the connection
        /// before sending other requests, some implementations may not follow this.
        /// Disabling strict mode allows the server to be more lenient with non-compliant
        /// clients, though this may lead to undefined behavior.
        public var isStrict: Bool

        /// The protocol versions the server serves, newest first.
        ///
        /// Handshake revisions are negotiated through `initialize`; stateless
        /// revisions (2026-07-28 and later) are served per request. Requests
        /// for other versions are rejected with -32022.
        public var protocolVersions: [String]

        /// Cache hints for results of cacheable methods that do not set their
        /// own, keyed by method name (for example `tools/list`). Applies to
        /// stateless requests only.
        public var cacheHints: [String: CacheHint]

        /// Cache hint for cacheable methods missing from ``cacheHints``.
        public var defaultCacheHint: CacheHint

        /// The most `subscriptions/listen` streams open at once. Further
        /// streams are refused with -32600. Zero refuses every stream;
        /// negative values clamp to zero.
        public var maximumSubscriptionStreams: Int {
            didSet { maximumSubscriptionStreams = max(0, maximumSubscriptionStreams) }
        }

        /// The most `subscriptions/listen` streams one principal may have open
        /// at once; further streams of that principal are refused with -32600.
        /// Applies only when ``Server/setSubscriptionPrincipal(_:)`` sets a
        /// resolver; callers without a principal share a single allowance.
        /// Zero refuses every stream when a resolver is configured, before
        /// resolving the caller. Negative values clamp to zero.
        public var maximumSubscriptionStreamsPerPrincipal: Int {
            didSet { maximumSubscriptionStreamsPerPrincipal = max(0, maximumSubscriptionStreamsPerPrincipal) }
        }

        /// The most resource URIs, and separately the most task IDs, that one
        /// `subscriptions/listen` stream may name. A stream that names more
        /// of either is refused with -32602. Zero permits no resource URIs or task IDs;
        /// negative values clamp to zero.
        public var maximumSubscriptionsPerStream: Int {
            didSet { maximumSubscriptionsPerStream = max(0, maximumSubscriptionsPerStream) }
        }

        /// The most application requests executing or delivering responses at once.
        /// `nil` (the default) keeps unlimited admission. Non-`nil` values clamp to at
        /// least one. Requests beyond this limit wait in ``maximumQueuedRequests`` or
        /// are refused with `MCPError.internalError("Server overloaded")` (-32603).
        /// Ping uses a separate bounded pool. Open subscription streams have their own limits.
        public var maximumConcurrentRequests: Int? {
            didSet { maximumConcurrentRequests = maximumConcurrentRequests.map { max(1, $0) } }
        }

        /// The most application request values waiting for execution, in FIFO order.
        /// Defaults to zero (refuse immediately at capacity); negative values clamp to
        /// zero. No handler task is created while a request waits. Applies only when
        /// ``maximumConcurrentRequests`` is non-`nil`.
        public var maximumQueuedRequests: Int {
            didSet { maximumQueuedRequests = max(0, maximumQueuedRequests) }
        }

        /// Creates a server configuration with default settings.
        public init() {
            self.isStrict = false
            self.protocolVersions = Version.stateless + Version.handshake
            self.cacheHints = [:]
            self.defaultCacheHint = .uncached
            self.maximumSubscriptionStreams = 1000
            self.maximumSubscriptionStreamsPerPrincipal = 100
            self.maximumSubscriptionsPerStream = 256
            self.maximumConcurrentRequests = nil
            self.maximumQueuedRequests = 0
        }

        /// Creates a server configuration.
        ///
        /// - Parameters:
        ///   - isStrict: See ``isStrict``.
        ///   - protocolVersions: See ``protocolVersions``.
        ///   - cacheHints: See ``cacheHints``.
        ///   - defaultCacheHint: See ``defaultCacheHint``.
        ///   - maximumSubscriptionStreams: See ``maximumSubscriptionStreams``.
        ///   - maximumSubscriptionStreamsPerPrincipal: See ``maximumSubscriptionStreamsPerPrincipal``.
        ///   - maximumSubscriptionsPerStream: See ``maximumSubscriptionsPerStream``.
        public init(
            isStrict: Bool = false,
            protocolVersions: [String] = Version.stateless + Version.handshake,
            cacheHints: [String: CacheHint] = [:],
            defaultCacheHint: CacheHint = .uncached,
            maximumSubscriptionStreams: Int = 1000,
            maximumSubscriptionStreamsPerPrincipal: Int = 100,
            maximumSubscriptionsPerStream: Int = 256
        ) {
            self.init(
                isStrict: isStrict,
                protocolVersions: protocolVersions,
                cacheHints: cacheHints,
                defaultCacheHint: defaultCacheHint,
                maximumSubscriptionStreams: maximumSubscriptionStreams,
                maximumSubscriptionStreamsPerPrincipal: maximumSubscriptionStreamsPerPrincipal,
                maximumSubscriptionsPerStream: maximumSubscriptionsPerStream,
                maximumConcurrentRequests: nil)
        }

        /// Creates a server configuration with explicit request admission settings.
        ///
        /// - Parameters:
        ///   - isStrict: See ``isStrict``.
        ///   - protocolVersions: See ``protocolVersions``.
        ///   - cacheHints: See ``cacheHints``.
        ///   - defaultCacheHint: See ``defaultCacheHint``.
        ///   - maximumSubscriptionStreams: See ``maximumSubscriptionStreams``.
        ///   - maximumSubscriptionStreamsPerPrincipal: See ``maximumSubscriptionStreamsPerPrincipal``.
        ///   - maximumSubscriptionsPerStream: See ``maximumSubscriptionsPerStream``.
        ///   - maximumConcurrentRequests: See ``maximumConcurrentRequests``.
        ///   - maximumQueuedRequests: See ``maximumQueuedRequests``.
        public init(
            isStrict: Bool = false,
            protocolVersions: [String] = Version.stateless + Version.handshake,
            cacheHints: [String: CacheHint] = [:],
            defaultCacheHint: CacheHint = .uncached,
            maximumSubscriptionStreams: Int = 1000,
            maximumSubscriptionStreamsPerPrincipal: Int = 100,
            maximumSubscriptionsPerStream: Int = 256,
            maximumConcurrentRequests: Int?,
            maximumQueuedRequests: Int = 0
        ) {
            self.isStrict = isStrict
            self.protocolVersions = protocolVersions
            self.cacheHints = cacheHints
            self.defaultCacheHint = defaultCacheHint
            self.maximumSubscriptionStreams = max(0, maximumSubscriptionStreams)
            self.maximumSubscriptionStreamsPerPrincipal = max(0, maximumSubscriptionStreamsPerPrincipal)
            self.maximumSubscriptionsPerStream = max(0, maximumSubscriptionsPerStream)
            self.maximumConcurrentRequests = maximumConcurrentRequests.map { max(1, $0) }
            self.maximumQueuedRequests = max(0, maximumQueuedRequests)
        }

        private enum CodingKeys: String, CodingKey {
            case isStrict = "strict"
            case protocolVersions, cacheHints, defaultCacheHint
            case maximumSubscriptionStreams
            case maximumSubscriptionStreamsPerPrincipal
            case maximumSubscriptionsPerStream
            case maximumConcurrentRequests, maximumQueuedRequests
        }

        /// Decodes a saved configuration, keeping the 0.12 `strict` key.
        /// Missing keys take their Swift defaults. Invalid subscription or request counts
        /// throw `DecodingError.dataCorrupted`.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Configuration()
            isStrict = try container.decodeIfPresent(Bool.self, forKey: .isStrict) ?? defaults.isStrict
            protocolVersions =
                try container.decodeIfPresent([String].self, forKey: .protocolVersions) ?? defaults.protocolVersions
            cacheHints = try container.decodeIfPresent([String: CacheHint].self, forKey: .cacheHints) ?? [:]
            defaultCacheHint =
                try container.decodeIfPresent(CacheHint.self, forKey: .defaultCacheHint) ?? defaults.defaultCacheHint
            maximumSubscriptionStreams =
                try container.decodeConfigurationCount(
                    forKey: .maximumSubscriptionStreams,
                    defaultValue: defaults.maximumSubscriptionStreams, minimumValue: 0)
            maximumSubscriptionStreamsPerPrincipal =
                try container.decodeConfigurationCount(
                    forKey: .maximumSubscriptionStreamsPerPrincipal,
                    defaultValue: defaults.maximumSubscriptionStreamsPerPrincipal, minimumValue: 0)
            maximumSubscriptionsPerStream =
                try container.decodeConfigurationCount(
                    forKey: .maximumSubscriptionsPerStream,
                    defaultValue: defaults.maximumSubscriptionsPerStream, minimumValue: 0)
            maximumConcurrentRequests = try container.decodeIfPresent(Int.self, forKey: .maximumConcurrentRequests)
            if let limit = maximumConcurrentRequests, limit < 1 {
                throw DecodingError.dataCorruptedError(
                    forKey: .maximumConcurrentRequests, in: container,
                    debugDescription: "maximumConcurrentRequests must be at least one")
            }
            maximumQueuedRequests = try container.decodeConfigurationCount(
                forKey: .maximumQueuedRequests, defaultValue: 0, minimumValue: 0)
        }
    }

    /// Renamed to ``Implementation``.
    @available(*, unavailable, renamed: "Implementation")
    public typealias Info = Implementation

    /// Server capabilities.
    ///
    /// Capability flags (`subscribe` and `listChanged`) declare what the server
    /// supports; they do not report that a change has happened, and declaring a
    /// flag sends nothing on its own — call ``Server/notify(_:)`` when a list or
    /// resource changes.
    ///
    /// At protocol 2026-07-28, a `subscriptions/listen` stream carries a
    /// list-changed kind or honors resource URIs only when the matching flag is
    /// `true`, and ``Client`` asks only for kinds the server declares. At
    /// handshake revisions (`2025-11-25` and earlier), ``Server/notify(_:)``
    /// does not read these flags.
    public struct Capabilities: Hashable, Codable, Sendable {
        /// The `resources` capability: the server serves resources.
        ///
        /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#capabilities
        public struct Resources: Hashable, Codable, Sendable {
            /// Whether the server declares support for resource subscriptions
            /// (`notifications/resources/updated`).
            ///
            /// With `true`, clients can call `resources/subscribe` (handshake)
            /// or name resource URIs in a `subscriptions/listen` filter
            /// (2026-07-28).
            public var subscribe: Bool
            /// Whether the server declares support for resource list-change
            /// notifications (`notifications/resources/list_changed`).
            public var listChanged: Bool

            /// Creates the `resources` capability.
            ///
            /// - Parameters:
            ///   - subscribe: Whether the server declares support for
            ///     `notifications/resources/updated` for subscribed resources.
            ///   - listChanged: Whether the server declares support for
            ///     `notifications/resources/list_changed`.
            public init(
                subscribe: Bool = false,
                listChanged: Bool = false
            ) {
                self.subscribe = subscribe
                self.listChanged = listChanged
            }

            private enum CodingKeys: String, CodingKey {
                case subscribe, listChanged
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                subscribe = try container.decodeFlag(forKey: .subscribe)
                listChanged = try container.decodeFlag(forKey: .listChanged)
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeFlag(subscribe, forKey: .subscribe)
                try container.encodeFlag(listChanged, forKey: .listChanged)
            }
        }

        /// The `tools` capability: the server serves tools.
        public struct Tools: Hashable, Codable, Sendable {
            /// Whether the server declares support for tool list-change
            /// notifications (`notifications/tools/list_changed`).
            public var listChanged: Bool

            /// Creates the `tools` capability.
            ///
            /// - Parameter listChanged: Whether the server declares support for
            ///   `notifications/tools/list_changed`.
            public init(listChanged: Bool = false) {
                self.listChanged = listChanged
            }

            private enum CodingKeys: String, CodingKey {
                case listChanged
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                listChanged = try container.decodeFlag(forKey: .listChanged)
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeFlag(listChanged, forKey: .listChanged)
            }
        }

        /// The `prompts` capability: the server serves prompts.
        public struct Prompts: Hashable, Codable, Sendable {
            /// Whether the server declares support for prompt list-change
            /// notifications (`notifications/prompts/list_changed`).
            public var listChanged: Bool

            /// Creates the `prompts` capability.
            ///
            /// - Parameter listChanged: Whether the server declares support for
            ///   `notifications/prompts/list_changed`.
            public init(listChanged: Bool = false) {
                self.listChanged = listChanged
            }

            private enum CodingKeys: String, CodingKey {
                case listChanged
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                listChanged = try container.decodeFlag(forKey: .listChanged)
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeFlag(listChanged, forKey: .listChanged)
            }
        }

        /// Logging capabilities
        public struct Logging: Hashable, Codable, Sendable {
            /// Creates the `logging` capability, which has no settings.
            public init() {}
        }

        /// Completions capabilities
        public struct Completions: Hashable, Codable, Sendable {
            /// Creates the `completions` capability, which has no settings.
            public init() {}
        }

        /// The `tasks` capability of protocol 2025-11-25 (SEP-1686): which
        /// task methods the server serves and which requests it runs as tasks.
        ///
        /// ``Server/serveTasks(with:)`` sets it for 2025-11-25 clients; at
        /// 2026-07-28 tasks are the `io.modelcontextprotocol/tasks` extension.
        public struct Tasks: Hashable, Codable, Sendable {
            /// Marker capability indicating the server serves `tasks/list`.
            public struct List: Hashable, Codable, Sendable {
                /// Creates the `tasks/list` capability marker.
                public init() {}
            }

            /// Marker capability indicating the server serves `tasks/cancel`.
            public struct Cancel: Hashable, Codable, Sendable {
                /// Creates the `tasks/cancel` capability marker.
                public init() {}
            }

            /// The requests that may run as tasks.
            public struct Requests: Hashable, Codable, Sendable {
                /// Tool requests that may run as tasks.
                public struct Tools: Hashable, Codable, Sendable {
                    /// Marker capability indicating `tools/call` may run as a task.
                    public struct Call: Hashable, Codable, Sendable {
                        /// Creates the `tools/call` task capability marker.
                        public init() {}
                    }

                    /// Present when `tools/call` may run as a task.
                    public var call: Call?

                    /// Creates the tool requests that may run as tasks.
                    ///
                    /// - Parameter call: See ``call``.
                    public init(call: Call? = nil) {
                        self.call = call
                    }
                }

                /// Tool requests that may run as tasks.
                public var tools: Tools?

                /// Creates the requests that may run as tasks.
                ///
                /// - Parameter tools: See ``tools``.
                public init(tools: Tools? = nil) {
                    self.tools = tools
                }
            }

            /// Present when the server serves `tasks/list`.
            public var list: List?
            /// Present when the server serves `tasks/cancel`.
            public var cancel: Cancel?
            /// The requests that may run as tasks.
            public var requests: Requests?

            /// Creates the `tasks` capability.
            ///
            /// - Parameters:
            ///   - list: See ``list``.
            ///   - cancel: See ``cancel``.
            ///   - requests: See ``requests``.
            public init(
                list: List? = nil, cancel: Cancel? = nil, requests: Requests? = nil
            ) {
                self.list = list
                self.cancel = cancel
                self.requests = requests
            }
        }

        /// Completions capabilities
        public var completions: Completions?
        /// Logging capabilities
        ///
        /// > Important: Logging is deprecated by the specification (SEP-2577) and can be removed in
        ///   the first revision released on or after 2027-07-28. It works on every revision that has
        ///   it. To migrate, log to stderr (stdio) or use OpenTelemetry.
        public var logging: Logging?
        /// Prompts capabilities
        public var prompts: Prompts?
        /// Resources capabilities
        public var resources: Resources?
        /// Tools capabilities
        public var tools: Tools?
        /// Task capabilities (2025-11-25)
        public var tasks: Tasks?
        /// Experimental features supported by the server
        public var experimental: [String: Value]?
        /// Protocol extensions supported by the server, keyed by extension
        /// identifier, with extension-defined settings (SEP-2133).
        public var extensions: [String: Value]?
        /// The skills extension settings (`io.modelcontextprotocol/skills`), stored in ``extensions``.
        public var skills: SkillsExtensionSettings? {
            get { SkillsExtensionSettings(extensions: extensions) }
            set {
                if let newValue {
                    var updated = extensions ?? [:]
                    updated[ExtensionID.skills] = newValue.value
                    extensions = updated
                } else {
                    extensions?.removeValue(forKey: ExtensionID.skills)
                    if extensions?.isEmpty == true { extensions = nil }
                }
            }
        }

        /// Creates empty server capabilities.
        public init() {
            self.completions = nil
            self.logging = nil
            self.prompts = nil
            self.resources = nil
            self.tools = nil
            self.experimental = nil
            self.extensions = nil
            self.tasks = nil
        }

        /// Creates server capabilities.
        ///
        /// - Parameters:
        ///   - completions: See ``completions``.
        ///   - logging: See ``logging``.
        ///   - prompts: See ``prompts``.
        ///   - resources: See ``resources``.
        ///   - tools: See ``tools``.
        ///   - experimental: See ``experimental``.
        ///   - extensions: See ``extensions``.
        ///   - tasks: See ``tasks``.
        public init(
            completions: Completions? = nil,
            logging: Logging? = nil,
            prompts: Prompts? = nil,
            resources: Resources? = nil,
            tools: Tools? = nil,
            experimental: [String: Value]? = nil,
            extensions: [String: Value]? = nil,
            tasks: Tasks? = nil
        ) {
            self.completions = completions
            self.logging = logging
            self.prompts = prompts
            self.resources = resources
            self.tools = tools
            self.experimental = experimental
            self.extensions = extensions
            self.tasks = tasks
        }
    }

    /// The server connection
    private var connection: (any Transport)?
    /// The server logger
    var logger: Logger? { connection?.logger }

    private let encoder = MCPJSON.makeSortedEncoder()
    private let decoder = MCPJSON.makeDecoder()

    /// The server's implementation information.
    public nonisolated let info: Implementation
    /// Pre-encoded `Value` for immutable `info`, reused across stateless response annotations.
    private nonisolated let encodedServerInfoValue: Value?
    /// Pre-built single-entry `Metadata` containing `info`, avoiding per-response dictionary
    /// allocation when handlers return results without custom `_meta`.
    private nonisolated let encodedServerInfoMeta: Metadata?
    /// Replaced by ``info``.
    @available(*, unavailable, message: "Use info.name")
    public nonisolated var name: String { fatalError() }
    /// Replaced by ``info``.
    @available(*, unavailable, message: "Use info.title")
    public nonisolated var title: String? { fatalError() }
    /// Replaced by ``info``.
    @available(*, unavailable, message: "Use info.version")
    public nonisolated var version: String { fatalError() }
    /// Instructions describing how to use the server and its features
    ///
    /// This can be used by clients to improve the LLM's understanding of
    /// available tools, resources, etc.
    /// It can be thought of like a "hint" to the model.
    /// For example, this information MAY be added to the system prompt.
    public nonisolated let instructions: String?
    /// The server capabilities
    public internal(set) var capabilities: Capabilities
    /// Whether capabilities are derived automatically from registered handlers.
    let derivesCapabilities: Bool
    /// Whether the caller explicitly declared `skills.directoryRead == true` in `Server.init`.
    private let explicitlyDeclaredDirectoryRead: Bool
    /// The server configuration
    public nonisolated let configuration: Configuration

    /// Request handlers, by method name. A request selects one only by the
    /// same code points: `ExactString` keys.
    private var methodHandlers: [ExactString: RequestHandlerBox<HandlerContext>] = [:]
    /// Typed fast-path reference to the installed `ListTools` handler when registered with `ListTools.self`,
    /// avoiding `Value` round-trips when `tools/call` inspects schemas or task support.
    private var typedListToolsHandler: (@Sendable (ListTools.Parameters, HandlerContext) async throws -> ListTools.Result)?
    /// The methods whose handler is the SDK's default, which `start` may
    /// replace; a handler registered with `setHandler(for:_:)` is never replaced.
    private var defaultHandlerMethods: Set<ExactString> = []
    /// High-level tool registry backing `addTool` / `removeTool`.
    var toolRegistry = ToolRegistry()
    /// High-level prompt registry backing `addPrompt` / `removePrompt`.
    var promptRegistry = PromptRegistry()
    /// High-level resource and template registry backing `addResource` / `addResourceTemplate`.
    var resourceRegistry = ResourceRegistry()
    /// High-level completion registry backing `addCompletion` / `removeCompletion`.
    var completionRegistry = CompletionRegistry()
    /// Warnings generated during registration before a transport logger is attached.
    private var pendingRegistryWarnings: [String] = []
    /// The level of the last `logging/setLevel` on this connection; `nil`
    /// before one, when every message is sent.
    private var clientLogLevel: LogLevel?
    /// Notification handlers, by method name (`ExactString`, as requests).
    private var notificationHandlers: [ExactString: [(id: Int, box: NotificationHandlerBox)]] = [:]
    /// Next unique registration token for notification handlers.
    private var nextNotificationHandlerID = 0
    /// Maximum number of inbound notifications buffered for user-registered handlers
    /// before newer notifications are dropped with a warning.
    private static let notificationQueueCapacity = 1024
    /// Inbound notifications queued for user-registered handlers, in arrival order.
    private var notificationQueue: AsyncStream<Message<AnyNotification>>.Continuation?
    /// Serial task draining `notificationQueue` off the receive loop so user
    /// notification handlers can await server-to-client requests without deadlock.
    private var notificationTask: Task<Void, Never>?
    /// Pending request tasks (for cancellation support)
    private var pendingRequestTasks: [ID: Task<EncodedHandlerResponse, Error>] = [:]
    /// Lifetime state for each pending request, cancelled alongside its handler task.
    private var pendingRequestLifetimes: [ID: RequestLifetime] = [:]
    /// Composite key for in-flight context sends so a stalled send from a prior
    /// connection generation or a cancelled request reusing the same ID cannot
    /// block a replacement request.
    private struct ContextSendKey: Hashable, Sendable {
        let generation: Int
        let lifetime: ObjectIdentifier
    }
    /// In-flight notification or server-to-client sends started from a request's `HandlerContext`,
    /// keyed by connection generation and request lifetime identity.
    private var activeContextSends: [ContextSendKey: Int] = [:]
    /// Waiters draining `activeContextSends` before writing the request's response.
    private var contextSendWaiters: [ContextSendKey: [UInt64: ResponseSlot<Void>]] = [:]
    /// Monotonic token generator for `contextSendWaiters` entries.
    private var nextContextSendWaiterID: UInt64 = 0
    /// Bounded per-connection FIFO queue for out-of-band error replies sent off the receive loop.
    ///
    /// Keeping the queue and its single serial drain task per connection preserves reply order,
    /// avoids dropping pipelined bursts on healthy transports, drains cleanly on graceful EOF,
    /// and isolates restarts from a wedged drain task on a stopped connection.
    private struct ErrorReplyQueue {
        struct Item: Sendable {
            let data: Data
            let requestID: ID?
            let admissionOwners: [ID: UInt64]
        }

        private var buffer: [Item?] = []
        private var head = 0
        private(set) var queuedBytes = 0
        private(set) var inFlightBytes = 0
        var isSending = false
        var isClosed = false
        var didLogDrop = false
        var didLogOversizedDrop = false
        var drainTask: Task<Void, Never>?
        var drainID: UInt64 = 0

        var queuedCount: Int { buffer.count - head }
        var pendingCount: Int { queuedCount + (isSending ? 1 : 0) }
        var totalBytes: Int { queuedBytes + inFlightBytes }
        var retainedBytes: Int { buffer.reduce(0) { $0 + ($1?.data.count ?? 0) } }
        var bufferCapacity: Int { buffer.capacity }

        func hasItemCapacity(itemCapacity: Int) -> Bool {
            !isClosed && pendingCount < itemCapacity
        }

        mutating func enqueue(_ item: Item, capacity: Int, byteCapacity: Int) -> Bool {
            let itemBytes = item.data.count
            guard !isClosed, pendingCount < capacity else { return false }
            guard totalBytes <= byteCapacity, itemBytes <= byteCapacity - totalBytes else {
                return false
            }
            buffer.append(item)
            queuedBytes += itemBytes
            return true
        }

        mutating func dequeue() -> Item? {
            guard head < buffer.count else { return nil }
            let item = buffer[head]
            buffer[head] = nil
            head += 1
            if head == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.capacity <= 128)
                head = 0
            } else if head >= 64 && head * 2 >= buffer.count {
                buffer.removeFirst(head)
                head = 0
            }
            guard let item else { return nil }
            queuedBytes -= item.data.count
            isSending = true
            inFlightBytes = item.data.count
            return item
        }

        mutating func completeSend() {
            isSending = false
            inFlightBytes = 0
        }

        mutating func close() {
            isClosed = true
        }

        mutating func reset() {
            drainID &+= 1
            drainTask?.cancel()
            drainTask = nil
            buffer.removeAll(keepingCapacity: false)
            head = 0
            queuedBytes = 0
            inFlightBytes = 0
            isSending = false
            isClosed = false
            didLogDrop = false
            didLogOversizedDrop = false
        }
    }
    /// Maximum number of out-of-band error replies buffered or actively sending per connection.
    static let errorReplyQueueCapacity = 1024
    /// Default maximum total bytes of out-of-band error replies buffered or actively sending per connection.
    static let defaultErrorReplyQueueByteCapacity = 4 << 20
    /// Maximum total bytes of out-of-band error replies buffered or actively sending per connection.
    var errorReplyQueueByteCapacity: Int = defaultErrorReplyQueueByteCapacity
    /// Maximum number of JSON-RPC batch requests executed concurrently within a single batch frame.
    static let maxBatchConcurrency = 64
    /// Maximum time graceful EOF waits for queued error replies to flush before cancelling them.
    var errorReplyDrainTimeout: Duration = .seconds(5)
    /// Per-connection bounded FIFO queue of out-of-band error replies.
    private var errorReplyQueue = ErrorReplyQueue()
    private var refusedRequestOwners: [ID: UInt64] = [:]
    /// Active plus queued out-of-band error replies (for tests).
    var inFlightErrorReplyCount: Int { errorReplyQueue.pendingCount }
    /// Active plus queued out-of-band error reply bytes (for tests).
    var inFlightErrorReplyBytes: Int { errorReplyQueue.totalBytes }
    /// Total payload bytes currently retained in `ErrorReplyQueue.buffer` slots (for tests).
    var retainedErrorReplyBufferBytes: Int { errorReplyQueue.retainedBytes }
    /// Backing storage capacity of `ErrorReplyQueue.buffer` (for tests).
    var errorReplyBufferCapacity: Int { errorReplyQueue.bufferCapacity }
    /// Number of out-of-band error replies JSON-encoded on the server actor (for tests).
    private(set) var errorReplyEncodeCount = 0
    /// Waiters currently parked in `drainContextSends` (for tests).
    var contextSendWaiterCount: Int {
        contextSendWaiters.values.reduce(0) { $0 + $1.count }
    }
    /// Active `HandlerContext` sends currently tracked (for tests).
    var activeContextSendCount: Int {
        activeContextSends.values.reduce(0, +)
    }
    /// Number of `drainContextSends` calls currently executing (for tests).
    private(set) var activeContextSendDrainCount = 0
    /// Number of received requests whose handler tasks have not registered yet (for tests).
    var startingRequestCount: Int { startingRequests.count }
    /// Number of active handler tasks currently tracked (for tests).
    var pendingRequestTaskCount: Int { pendingRequestTasks.count }
    /// Active JSON-RPC batch execution tasks for the current connection.
    private var activeBatchTasks: [UInt64: Task<Void, Never>] = [:]
    /// Monotonic token generator for `activeBatchTasks`.
    private var nextBatchToken: UInt64 = 0
    /// Requests received whose handler task is not registered yet, and
    /// whether `notifications/cancelled` arrived for them meanwhile.
    private var startingRequests: [ID: Bool] = [:]
    private struct AdmissionWork: Sendable {
        let token: UInt64
        let generation: Int
        let request: AnyRequest?
        let rawData: Data?
        let paramsMaterialized: Bool
        let batchToken: UInt64?
        let batchIndex: Int?
        var requiresApplicationSlot = false
        var usesPingCapacity: Bool { request?.method == Ping.name && !requiresApplicationSlot }
    }

    private struct AdmissionFIFO {
        private(set) var entries: [AdmissionWork?] = []
        private var head = 0
        private var indices: [ID: Int] = [:]
        private(set) var count = 0
        mutating func append(_ work: AdmissionWork) {
            if let id = work.request?.id { indices[id] = entries.count }
            entries.append(work)
            count += 1
        }
        mutating func popFirst() -> AdmissionWork? {
            while head < entries.count {
                let value = entries[head]
                entries[head] = nil
                head += 1
                if let value {
                    if let id = value.request?.id { indices.removeValue(forKey: id) }
                    count -= 1
                    compact()
                    return value
                }
            }
            compact()
            return nil
        }
        mutating func remove(id: ID) -> AdmissionWork? {
            guard let index = indices.removeValue(forKey: id) else { return nil }
            let work = entries[index]
            entries[index] = nil
            count -= 1
            compact()
            return work
        }
        private mutating func compact() {
            if count == 0 {
                entries = []; indices = [:]; head = 0
            } else if (entries.count > 128 && count < entries.count / 2)
                || (head >= 64 && head >= entries.count / 2)
            {
                var compacted: [AdmissionWork?] = []
                compacted.reserveCapacity(count)
                indices.removeAll(keepingCapacity: true)
                for index in head..<entries.count {
                    guard let work = entries[index] else { continue }
                    if let id = work.request?.id { indices[id] = compacted.count }
                    compacted.append(work)
                }
                entries = compacted
                head = 0
            }
        }
    }

    private struct AdmissionBatch {
        var replies: [BatchReply?]
        var remaining: Int
        var owners: [ID: UInt64] = [:]
        var containsApplicationRequests = false
    }

    private var admissionFIFO = AdmissionFIFO()
    private var admissionOwners: [ID: UInt64] = [:]
    private var admissionWork: [UInt64: AdmissionWork] = [:]
    private var admissionTasks: [UInt64: Task<Void, Never>] = [:]
    private var applicationSlots: Set<UInt64> = []
    private var pingSlots: Set<UInt64> = []
    private var admissionBatches: [UInt64: AdmissionBatch] = [:]
    private var nextAdmissionToken: UInt64 = 0
    static let maximumConcurrentPingRequests = 4
    /// Running application work, including responses still being delivered (for tests).
    var activeApplicationRequestCount: Int { applicationSlots.count }
    /// Raw frame bytes retained by queued requests (for tests).
    var queuedApplicationRequestRawByteCount: Int {
        admissionFIFO.entries.compactMap { $0?.rawData?.count }.reduce(0, +)
    }
    /// Decoded application requests awaiting execution, without handler tasks (for tests).
    var queuedApplicationRequestCount: Int { admissionFIFO.count }
    /// Queue storage includes a bounded number of cleared slots (for tests).
    var queuedApplicationRequestStorageCount: Int { admissionFIFO.entries.count }
    /// Ping handlers and replies in progress in the separate pool (for tests).
    var activePingRequestCount: Int { pingSlots.count }

    /// The methods of requests sent while no client request was handled,
    /// each logged once per connection (SEP-2260).
    private var unassociatedRequestMethods: Set<String> = []
    /// The methods of stateless requests refused because their capability is
    /// not declared although they have a handler, each logged once per connection.
    private var undeclaredCapabilityMethods: Set<String> = []
    /// Tool names logged as invalid or duplicate (SEP-986).
    private var toolNameWarnings = ToolNameWarnings()
    /// The `toolRegistry.generation` already checked for SEP-986 tool-name warnings on this connection.
    private var warnedToolRegistryGeneration: UInt64?

    /// Runs and keeps tasks; set by ``serveTasks(with:)``.
    private var taskManager: TaskManager?

    /// The resources the server answers before the application's handlers;
    /// set by ``serveAppResources(_:listsInResources:)`` and
    /// ``serveSkills(from:listsInResources:)``.
    private var builtInResourceSources: [BuiltInResourceSource] = []
    /// State of this server's observer of `taskManager`'s changes.
    private enum TaskObserverState {
        case idle
        case registering(attempt: Int, generation: Int, manager: TaskManager, task: Task<Void, Never>)
        case registered(generation: Int, manager: TaskManager, token: Int)
    }
    private var taskObserverState: TaskObserverState = .idle
    private var nextTaskObserverAttempt = 0
    var taskObserver: Int? {
        if case .registered(_, _, let token) = taskObserverState { return token }
        return nil
    }
    /// Concurrent callers awaiting an in-flight `observeTasks(_:)` registration (for tests).
    private(set) var taskObserverWaiters = 0
    /// Suspends observer registration in lifecycle tests.
    private var beforeAddingTaskObserver: (@Sendable () async -> Void)?
    /// Suspends observer removal during loop-end teardown in lifecycle tests.
    private var beforeRemovingTaskObserver: (@Sendable () async -> Void)?
    /// The 2025-11-25 tasks this server created, by the status last sent in
    /// `notifications/tasks/status`, with when each task expires.
    private var notifiedTasks: [String: (status: TaskStatus, expiresAt: Date?)] = [:]

    /// Pending requests sent to the client, awaiting responses, paired with the
    /// originating client request ID so withdrawals and deprecated `cancelRequest`
    /// route on the same stream.
    private var pendingRequests: [ID: (pending: AnyPendingRequest, relatedRequestID: ID?)] = [:]
    /// Lifecycle phase of a server-to-client request before its initial
    /// `connection.send` completes. Keeping these phases in one map ensures
    /// `send`, `withdraw`, and `stop()` stay consistent.
    private enum OutgoingRequestPhase {
        /// Created by `send(_:)` but not yet registered in `pendingRequests`.
        case unsent
        /// Initial `connection.send` is in flight; registered in
        /// `pendingRequests` unless the client already answered before send returned.
        case sending
        /// Withdrawn while `connection.send` was in flight; its withdrawal
        /// notification and caller resume wait until that send completes.
        case withdrawnWhileSending(
            pending: AnyPendingRequest, relatedRequestID: ID?, lifetime: RequestLifetime?, reason: String?)
    }
    private var outgoingRequestPhases: [ID: OutgoingRequestPhase] = [:]
    /// Server-to-client send tasks currently running their send or post-send cleanup (for tests).
    private(set) var inFlightSendCount = 0
    /// Completed `withdraw(_:relatedTo:lifetime:reason:)` calls (for tests).
    private(set) var completedWithdrawalCount = 0
    /// Optional hook run before `send(_:)` registers a request (for tests).
    private var beforeRegisteringOutgoingRequest: (@Sendable () async -> Void)?
    /// Incremented by ``stop()``. Work started for a connection that `stop()`
    /// ended carries the old value: a request received on it is not answered,
    /// and a request to its client that was not sent yet is not sent.
    private var connectionGeneration = 0

    /// Whether the server is initialized
    private var isInitialized = false
    /// Server capabilities negotiated in `initialize` for the active stateful handshake session.
    private var negotiatedCapabilities: Capabilities?
    /// Pending handshake `list_changed` notifications awaiting serialized FIFO delivery.
    private var pendingHandshakeListChanged: [(method: String, data: Data)] = []
    /// The active drain task sending `pendingHandshakeListChanged`.
    private var handshakeListChangedDrainTask: Task<Void, Never>?
    /// Monotonic identifier for `handshakeListChangedDrainTask` to avoid stale cleanup.
    private var handshakeListChangedDrainID: UInt64 = 0
    /// The client information
    private var clientInfo: Implementation?
    /// The client capabilities
    private var clientCapabilities: Client.Capabilities?
    /// The protocol version
    private var protocolVersion: String?
    /// Open `subscriptions/listen` streams.
    private var listeners: [Int: Listener] = [:]
    /// Admitted `subscriptions/listen` requests still completing async setup before entering `listeners`.
    private var inFlightListenCount = 0
    /// Combined open and reserved in-flight `subscriptions/listen` counts per principal.
    private var listenerCountsByPrincipal: [SubscriptionPrincipal: Int] = [:]
    private var nextListenerToken = 0
    /// The tasks handling `subscriptions/listen` requests, by request id, so
    /// that ``stop()`` can wait for the results of the streams it ends.
    private var listenRequests: [ID: Task<Void, Never>] = [:]
    /// Request IDs of `subscriptions/listen` streams that opened (entered
    /// `listeners`) and have not finished their teardown response yet.
    private var openedListenRequestIDs: Set<ID> = []
    /// Maximum time ``stop()`` waits for open `subscriptions/listen` streams to
    /// flush their final results before cancelling them and disconnecting.
    var listenDrainTimeout: Duration = .seconds(5)
    /// Whether a ``stop()`` is in progress: a listen stream that would open
    /// meanwhile is refused, another ``stop()`` or a `start` waits for this one, and
    /// a `start` that is connecting counts as stopped.
    private var isStopping = false
    /// Whether a waiter resumed from ``stopWaiters`` has not yet handed off to the next
    /// one. Keeping new callers queued until it runs preserves FIFO order across queued
    /// `start` and `stop()` calls.
    private var isDrainingStopWaiters = false
    /// The ``stop()`` and `start` calls that wait for the stop in progress to finish.
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    /// The task for the message handling loop
    private var task: Task<Void, Never>?
    /// How the last run ended, for ``waitUntilFinished()``: `nil` from the moment
    /// ``start(transport:)`` begins a run until its
    /// loop ends, `stop()` ends it, or `start` fails. Before the first start it is a normal
    /// end, so a wait returns at once.
    private var loopOutcome: Result<Void, any Swift.Error>? = .success(())
    /// Counts the runs started, so the end of a replaced run doesn't settle the current one.
    private var loopRun = 0
    /// The run currently executing ``cleanUpAfterLoopEnd(run:error:)`` and the
    /// failure it ended with, or `nil` when no loop teardown is in progress.
    private var endingLoop: (run: Int, failure: MCPError)?
    /// Counts executions of ``cleanUpAfterLoopEnd(run:error:)`` whose `defer` has finished.
    /// Tests wait on it to synchronize past teardown cleanup.
    private(set) var completedLoopEndCleanups = 0
    /// The callers of ``waitUntilFinished()`` waiting for the current run to end.
    private var loopWaiters: [CheckedContinuation<Void, any Swift.Error>] = []
    /// Runs before requests not covered by an initialized session; set at `Server.init`.
    private let admissionCheck: AdmissionCheck?

    /// Checks tool arguments and results against their schemas; `nil` when off.
    nonisolated let schemaEngine: (any JSONSchemaEngine)?

    /// A check that runs before requests not covered by an initialized session, with the
    /// request's context. Throwing refuses the request: an ``MCPError`` is sent as is, any other
    /// error as -32600.
    ///
    /// The check runs in the dispatcher before the handler (including when the application
    /// replaces the built-in `initialize` handler):
    /// - for `initialize` at the handshake revisions, with `clientInfo` and `clientCapabilities`
    ///   read from its parameters;
    /// - for every 2026-07-28 request, with the values from its `_meta`;
    /// - behind ``StatelessHTTPServerTransport``, for every handshake request other than
    ///   `initialize`, with `nil` client info and capabilities (the request has no session);
    /// - for any handshake request received before a session is initialized (such as `ping` or
    ///   requests on a non-strict server), with `nil` client info and capabilities.
    ///
    /// It does not run for later requests of an initialized handshake session.
    public typealias AdmissionCheck = @Sendable (HandlerContext) async throws -> Void

    /// Seals and verifies `requestState` at 2026-07-28; `nil` when disabled.
    private nonisolated let requestStateBoundary: RequestStateBoundary?

    /// Creates a server with its name and version.
    ///
    /// When `capabilities` is `nil` (the default), capabilities are derived
    /// automatically from the handlers registered with ``setHandler(for:_:)``,
    /// high-level registrations (`addTool`, ``addPrompt(_:handler:)``,
    /// ``addResource(_:handler:)``, ``addResourceTemplate(_:handler:)``,
    /// ``addCompletion(for:argument:handler:)``),
    /// and SDK extensions such as ``serveTasks(with:)``,
    /// ``serveSkills(from:listsInResources:)``, and
    /// ``serveAppResources(_:listsInResources:)``. High-level registrations for
    /// tools, prompts, and resources automatically enable `listChanged: true`.
    ///
    /// Pass explicit capabilities (for example to advertise `listChanged` with
    /// low-level ``setHandler(for:_:)``, `.resources(subscribe: true)` for
    /// 2026-07-28 `subscriptions/listen` without handshake subscribe handlers,
    /// the built-in `logging/setLevel` handler, `experimental` or `extensions`
    /// settings, or `[]` to disable derivation) as an array literal or
    /// ``Capabilities`` value:
    /// ```swift
    /// let server = Server(
    ///     name: "my-server",
    ///     version: "1.0.0",
    ///     capabilities: [.tools(listChanged: true), .resources(subscribe: true)],
    ///     configuration: [.strict]
    /// )
    /// ```
    ///
    /// For additional implementation metadata (`title`, `description`,
    /// `websiteURL`, or `icons`), use
    /// ``init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)``.
    ///
    /// - Parameters:
    ///   - name: The server's implementation name.
    ///   - version: The server's implementation version.
    ///   - instructions: How to use the server, for the client's model.
    ///   - capabilities: The features the server provides, or `nil` to derive
    ///     them automatically from registered handlers.
    ///   - configuration: Protocol and validation settings.
    ///   - requestStateProtection: How the `requestState` of input-required
    ///     results is protected at 2026-07-28 (SEP-2322).
    ///   - admissionCheck: An optional check that runs before requests not
    ///     covered by an initialized session. See ``AdmissionCheck``.
    public init(
        name: String,
        version: String,
        instructions: String? = nil,
        capabilities: Server.Capabilities? = nil,
        configuration: Configuration = .default,
        requestStateProtection: RequestStateProtection = .ephemeral(),
        admissionCheck: AdmissionCheck? = nil
    ) {
        self.init(
            info: Implementation(name: name, version: version),
            instructions: instructions,
            capabilities: capabilities,
            configuration: configuration,
            requestStateProtection: requestStateProtection,
            admissionCheck: admissionCheck,
            schemaEngine: nil
        )
    }

    /// Creates a server that checks tool arguments and results against their schemas.
    ///
    /// The same as ``init(name:version:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)``,
    /// plus `schemaEngine`.
    ///
    /// - Parameters:
    ///   - name: The server's implementation name.
    ///   - version: The server's implementation version.
    ///   - instructions: How to use the server, for the client's model.
    ///   - capabilities: The features the server provides, or `nil` to derive
    ///     them automatically from registered handlers.
    ///   - configuration: Protocol and validation settings.
    ///   - requestStateProtection: How the `requestState` of input-required
    ///     results is protected at 2026-07-28 (SEP-2322).
    ///   - admissionCheck: An optional check that runs before requests not
    ///     covered by an initialized session. See ``AdmissionCheck``.
    ///   - schemaEngine: The JSON Schema engine that registered tools use to check
    ///     their arguments and results, or `nil` for no checks. See ``JSONSchemaEngine``.
    public init(
        name: String,
        version: String,
        instructions: String? = nil,
        capabilities: Server.Capabilities? = nil,
        configuration: Configuration = .default,
        requestStateProtection: RequestStateProtection = .ephemeral(),
        admissionCheck: AdmissionCheck? = nil,
        schemaEngine: (any JSONSchemaEngine)?
    ) {
        self.init(
            info: Implementation(name: name, version: version),
            instructions: instructions,
            capabilities: capabilities,
            configuration: configuration,
            requestStateProtection: requestStateProtection,
            admissionCheck: admissionCheck,
            schemaEngine: schemaEngine
        )
    }

    /// Creates a server.
    ///
    /// When `capabilities` is `nil` (the default), capabilities are derived
    /// automatically from the handlers registered with ``setHandler(for:_:)``,
    /// high-level registrations (`addTool`, ``addPrompt(_:handler:)``,
    /// ``addResource(_:handler:)``, ``addResourceTemplate(_:handler:)``,
    /// ``addCompletion(for:argument:handler:)``),
    /// and SDK extensions such as ``serveTasks(with:)``,
    /// ``serveSkills(from:listsInResources:)``, and
    /// ``serveAppResources(_:listsInResources:)``. High-level registrations for
    /// tools, prompts, and resources automatically enable `listChanged: true`.
    /// Pass explicit capabilities (for example to advertise `listChanged` with
    /// low-level ``setHandler(for:_:)``, `.resources(subscribe: true)`
    /// for 2026-07-28 `subscriptions/listen` without handshake subscribe
    /// handlers, the built-in `logging/setLevel` handler, `experimental` or
    /// `extensions` settings, or `[]` to disable automatic derivation).
    ///
    /// - Parameters:
    ///   - info: The server's name, version, and display details.
    ///   - instructions: How to use the server, for the client's model.
    ///   - capabilities: The features the server provides, or `nil` to derive
    ///     them automatically from registered handlers.
    ///   - configuration: Protocol and validation settings.
    ///   - requestStateProtection: How the `requestState` of input-required
    ///     results is protected at 2026-07-28 (SEP-2322). The default uses a
    ///     key held only by this process; servers with several instances pass
    ///     shared keys. Pass ``RequestStateProtection/unprotected`` to disable
    ///     protection only when the state cannot affect authorization, resource
    ///     access, or business logic.
    ///   - admissionCheck: An optional check that runs before requests not
    ///     covered by an initialized session. See ``AdmissionCheck``.
    public init(
        info: Implementation,
        instructions: String? = nil,
        capabilities: Server.Capabilities? = nil,
        configuration: Configuration = .default,
        requestStateProtection: RequestStateProtection = .ephemeral(),
        admissionCheck: AdmissionCheck? = nil
    ) {
        self.init(
            info: info,
            instructions: instructions,
            capabilities: capabilities,
            configuration: configuration,
            requestStateProtection: requestStateProtection,
            admissionCheck: admissionCheck,
            schemaEngine: nil
        )
    }

    /// Creates a server that checks tool arguments and results against their schemas.
    ///
    /// The same as ``init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)``,
    /// plus `schemaEngine`.
    ///
    /// - Parameters:
    ///   - info: The server's name, version, and display details.
    ///   - instructions: How to use the server, for the client's model.
    ///   - capabilities: The features the server provides, or `nil` to derive
    ///     them automatically from registered handlers.
    ///   - configuration: Protocol and validation settings.
    ///   - requestStateProtection: How the `requestState` of input-required
    ///     results is protected at 2026-07-28 (SEP-2322).
    ///   - admissionCheck: An optional check that runs before requests not
    ///     covered by an initialized session. See ``AdmissionCheck``.
    ///   - schemaEngine: The JSON Schema engine that registered tools use to check
    ///     their arguments and results, or `nil` for no checks. See ``JSONSchemaEngine``.
    public init(
        info: Implementation,
        instructions: String? = nil,
        capabilities: Server.Capabilities? = nil,
        configuration: Configuration = .default,
        requestStateProtection: RequestStateProtection = .ephemeral(),
        admissionCheck: AdmissionCheck? = nil,
        schemaEngine: (any JSONSchemaEngine)?
    ) {
        self.schemaEngine = schemaEngine
        self.info = info
        let serverInfoValue = try? Value(encoding: info)
        self.encodedServerInfoValue = serverInfoValue
        self.encodedServerInfoMeta = serverInfoValue.map { Metadata(fields: [MetaKey.serverInfo: $0]) }
        self.capabilities = capabilities ?? Capabilities()
        self.derivesCapabilities = capabilities == nil
        self.explicitlyDeclaredDirectoryRead = capabilities?.skills?.directoryRead == true
        self.configuration = configuration
        self.instructions = instructions
        self.admissionCheck = admissionCheck
        self.requestStateBoundary =
            requestStateProtection.isEnabled
            ? RequestStateBoundary(
                protection: requestStateProtection,
                audience: requestStateProtection.audience ?? info.name)
            : nil
    }

    /// Replaced by ``init(info:instructions:capabilities:configuration:requestStateProtection:admissionCheck:)``.
    @available(
        *, unavailable,
        message: "Pass title, description, websiteURL, or icons through Implementation: Server(info: Implementation(...), ...)"
    )
    public init(
        name: String,
        version: String,
        title: String? = nil,
        description: String? = nil,
        websiteUrl: String? = nil,
        icons: [Icon]? = nil,
        instructions: String? = nil,
        capabilities: Server.Capabilities = .init(),
        configuration: Configuration = .default
    ) {
        fatalError()
    }

    /// Starts the server on `transport`.
    ///
    /// `start` adds the SDK's handlers for `initialize`, `ping`,
    /// `logging/setLevel` (with the `logging` capability),
    /// `subscriptions/listen` and `server/discover`, except where a handler
    /// registered with ``setHandler(for:_:)`` exists: that one is
    /// kept. An application `Initialize` handler replaces the SDK's default
    /// version negotiation; when it returns a result on a stateful
    /// connection, the server records the client's info and capabilities,
    /// the returned `protocolVersion`, and marks the session initialized.
    /// Any ``AdmissionCheck`` passed to `Server.init` still runs before the
    /// handler.
    ///
    /// A call while ``stop()`` is in progress waits until that `stop()` has
    /// disconnected its transport, and then begins a new run.
    ///
    /// - Parameter transport: The transport to use for the server. `start` calls its
    ///   ``Transport/connect()``, so pass one that is not connected yet.
    /// - Throws: The error ``Transport/connect()`` throws;
    ///   ``MCPError/alreadyConnected`` when the server is already starting or running;
    ///   or ``MCPError/connectionClosed`` when ``stop()`` is called while `start` is
    ///   preparing or connecting and `connect()` does not throw first. When `start` fails after beginning a run
    ///   without a ``stop()``, the run fails with the error: ``waitUntilFinished()``
    ///   throws it until the next `start`. A ``stop()`` meanwhile ends the run normally
    ///   instead.
    public func start(
        transport: any Transport
    ) async throws {
        // A stop() in progress releases the waiters of its run once it has disconnected:
        // the next run begins after that, in FIFO order across queued start/stop calls.
        var needsStopWaiterHandoff = false
        while isStopping || (isDrainingStopWaiters && !needsStopWaiterHandoff) {
            needsStopWaiterHandoff = false
            await withCheckedContinuation { stopWaiters.append($0) }
            needsStopWaiterHandoff = true
        }
        defer {
            if needsStopWaiterHandoff {
                resumeNextStopWaiter()
            }
        }
        guard loopOutcome != nil else {
            throw MCPError.alreadyConnected
        }
        if connection != nil || task != nil {
            // A previous run ended on its own without stop(): tear down its
            // connection state and disconnect its transport before starting the
            // new run, keeping concurrent start()/stop() calls queued until done.
            isStopping = true
            isDrainingStopWaiters = false
            needsStopWaiterHandoff = true
            do {
                defer { isStopping = false }
                await tearDownConnection()
            }
        }
        // A new run begins: from here on waitUntilFinished() waits for it, not for the
        // outcome of the run before.
        loopRun += 1
        let run = loopRun
        loopOutcome = nil
        // No stop() is in progress here. One in progress later, or one that has
        // incremented the generation, stopped this run while it connected: a stop() sets
        // isStopping before it first suspends, and increments the generation only after.
        let generation = connectionGeneration
        func stopped() -> Bool { isStopping || connectionGeneration != generation || run != loopRun }
        isInitialized = false
        negotiatedCapabilities = nil
        pendingHandshakeListChanged.removeAll()
        handshakeListChangedDrainTask?.cancel()
        handshakeListChangedDrainTask = nil
        resetRequestAdmission()
        errorReplyQueue.reset()
        refusedRequestOwners.removeAll()
        let staleBatchTasks = activeBatchTasks
        activeBatchTasks = [:]
        for batchTask in staleBatchTasks.values {
            batchTask.cancel()
        }
        clientInfo = nil
        clientCapabilities = nil
        protocolVersion = nil
        servedStatelessRequest = false
        clientLogLevel = nil
        notifiedTasks = [:]
        self.connection = transport
        if !pendingRegistryWarnings.isEmpty {
            let warnings = pendingRegistryWarnings
            pendingRegistryWarnings = []
            for warning in warnings {
                logger?.warning("\(warning)")
            }
        }
        registerDefaultHandlers()
        // Hand off the queue before the first suspension so any waiter behind us
        // (such as a queued stop() or second start()) observes this run.
        if needsStopWaiterHandoff {
            needsStopWaiterHandoff = false
            resumeNextStopWaiter()
        }
        do {
            await transport.prepare(servingProtocolVersions: configuration.protocolVersions)
            guard !stopped() else {
                throw MCPError.connectionClosed
            }
            try await transport.connect()
            guard !stopped() else {
                // stop() disconnects the transport, if it has not yet, and ends the run.
                await transport.disconnect()
                throw MCPError.connectionClosed
            }
        } catch {
            // Fails the run's waiters with the error. After a stop(), that stop() ends
            // the run normally once it has disconnected the transport.
            if !stopped() {
                self.connection = nil
                loopDidEnd(run: run, error: error)
            }
            throw error
        }

        logger?.debug(
            "Server started", metadata: ["name": "\(info.name)", "version": "\(info.version)"]
        )

        // User notification handlers run in arrival order, outside the receive loop,
        // so a handler may await server-to-client requests without deadlocking.
        let (inboundNotifications, notificationContinuation) = AsyncStream<Message<AnyNotification>>.makeStream(
            bufferingPolicy: .bufferingOldest(Self.notificationQueueCapacity)
        )
        notificationQueue = notificationContinuation
        notificationTask = Task { [weak self] in
            for await message in inboundNotifications {
                guard !Task.isCancelled, let self else { break }
                guard await self.handleQueuedNotification(message, generation: generation) else { break }
            }
        }

        // Start message handling loop
        task = Task {
            var streamError: (any Swift.Error)?
            do {
                let stream = await transport.receive()
                for try await data in stream {
                    if Task.isCancelled { break }  // Check cancellation inside loop

                    do {
                        // Dispatch by first non-whitespace byte: skip batch decoding for single JSON objects.
                        // Include 0xEF so UTF-8 BOM-prefixed batch arrays still reach JSONDecoder.
                        let firstByte = MCPJSON.firstNonWhitespaceByte(in: data)
                        if (firstByte == 0x5B || firstByte == 0xEF),
                            let batch = try? decoder.decode(Server.Batch.self, from: data)
                        {
                            // Recorded before the task, as for a single request,
                            // so that a cancellation arriving first is kept.
                            let admitted = admittingRequests(of: batch)
                            // Answers to this server's requests (JSON-RPC 2.0
                            // §6) resume their callers now, not after the
                            // batch's requests are handled.
                            for case .response(let response) in batch.items {
                                await handleResponse(response)
                            }
                            for case .invalidResponse(let id?, _) in batch.items {
                                failPendingRequest(answeredBy: id)
                            }
                            // Dispatch empty and error-only batches synchronously into the bounded
                            // error-reply queue; run batches with requests in a tracked task off
                            // the receive loop so handlers can await bridged input requests.
                            dispatchIncomingBatch(admitted, generation: generation)
                        } else if firstByte == 0x7B,
                            let scanned = TopLevelJSONScanner.scan(data, inspectParams: true),
                            scanned.jsonrpcIs2_0
                        {
                            if let method = scanned.method, let id = scanned.id,
                                !scanned.hasResult, !scanned.hasError,
                                let fast = Self.decodeFastRequest(
                                    data, id: id, method: method, paramsMetaRange: scanned.paramsMetaRange,
                                    decoder: decoder)
                            {
                                dispatchIncomingRequest(
                                    fast.request, rawData: data,
                                    paramsMaterialized: fast.paramsMaterialized,
                                    generation: generation)
                            } else if !scanned.hasID, scanned.method != nil,
                                !scanned.hasResult, !scanned.hasError,
                                let message = try? decoder.decode(AnyMessage.self, from: data)
                            {
                                dispatchIncomingNotification(message, generation: generation)
                            } else if !scanned.hasMethod,
                                scanned.hasResult != scanned.hasError,
                                scanned.id != nil || (scanned.idIsNull && scanned.hasError),
                                let response = try? decoder.decode(AnyResponse.self, from: data)
                            {
                                await handleResponse(response)
                            } else {
                                try await handleSlowPathMessage(data, decoder: decoder, generation: generation)
                            }
                        } else {
                            try await handleSlowPathMessage(data, decoder: decoder, generation: generation)
                        }
                    } catch {
                        // Unreadable messages are answered above; errors from
                        // notification handling are only logged.
                        logger?.error(
                            "Error processing message", metadata: ["error": "\(LogRedaction.error(error))"])
                    }
                }
            } catch {
                // The stream threw. An error after stop() cancelled the loop is part of
                // stopping, and connectionClosed means the peer closed the connection: the
                // normal end, like a stream that finishes. Any other error, a
                // CancellationError from the stream of a loop stop() did not cancel included,
                // is a failure of the transport, for example a stdio read.
                if Task.isCancelled || isStopping {
                    logger?.debug(
                        "Message handling loop ended by stop()", metadata: ["error": "\(LogRedaction.error(error))"])
                } else if case .connectionClosed? = error as? MCPError {
                    logger?.debug("Connection closed by the peer", metadata: [:])
                } else {
                    logger?.error(
                        "Fatal error in message handling loop", metadata: ["error": "\(LogRedaction.error(error))"])
                    streamError = error
                }
            }
            logger?.debug("Server finished", metadata: [:])
            // Cancelled by stop() (or stop() is already in progress), which settles the
            // waiters once it has disconnected.
            if !Task.isCancelled && !isStopping {
                await cleanUpAfterLoopEnd(run: run, error: streamError)
            }
        }
    }

    /// Replaced by the `admissionCheck` parameter of `Server.init`.
    @available(
        *, unavailable,
        message: "Pass the check to Server.init(info:...admissionCheck:); it runs for initialize and for every stateless request"
    )
    public func start(
        transport: any Transport,
        initializeHook: @escaping @Sendable (Implementation, Client.Capabilities) async throws -> Void
    ) async throws {
        fatalError()
    }

    private static func loopFailureError(for error: (any Swift.Error)?) -> MCPError {
        if let mcpError = error as? MCPError {
            return mcpError
        } else if let error {
            return .transportError(error)
        } else {
            return .connectionClosed
        }
    }

    private func drainPendingOutgoingRequests(throwing failure: MCPError) {
        let pendingRequestsToFail = self.pendingRequests
        self.pendingRequests = [:]
        let phasesToFail = self.outgoingRequestPhases
        self.outgoingRequestPhases = [:]
        for (_, entry) in pendingRequestsToFail {
            entry.pending.resume(throwing: failure)
        }
        for (_, phase) in phasesToFail {
            if case .withdrawnWhileSending(let pending, _, _, _) = phase {
                pending.resume(throwing: CancellationError())
            }
        }
    }

    /// Tears down in-flight connection state when the receive loop ends on its own
    /// (EOF or fatal transport error) without ``stop()``, failing pending outgoing
    /// requests, closing open subscriptions, cancelling non-listen handlers, and
    /// detaching the task observer before settling ``waitUntilFinished()``.
    ///
    /// Leaves `connection` and `connectionGeneration` intact so a subsequent
    /// ``stop()`` or ``start(transport:)`` still disconnects the transport cleanly
    /// and preserves post-EOF task observer semantics.
    private func cleanUpAfterLoopEnd(run: Int, error: (any Swift.Error)?) async {
        guard run == loopRun, loopOutcome == nil, !Task.isCancelled, !isStopping else { return }

        let failure = Self.loopFailureError(for: error)
        endingLoop = (run: run, failure: failure)
        resetRequestAdmission(keepingOpenListeners: true)
        defer {
            if endingLoop?.run == run, !isStopping {
                endingLoop = nil
            }
            completedLoopEndCleanups += 1
        }

        closeSubscriptions()

        let openListenIDs = openedListenRequestIDs
        let openListenLifetimes = Set(
            openListenIDs.compactMap { pendingRequestLifetimes[$0].map(ObjectIdentifier.init) })
        let handlerIDsToCancel = pendingRequestTasks.keys.filter { !openListenIDs.contains($0) }
        for id in handlerIDsToCancel {
            pendingRequestLifetimes.removeValue(forKey: id)?.cancel()
            pendingRequestTasks.removeValue(forKey: id)?.cancel()
        }
        let batchTasksToCancel = activeBatchTasks
        activeBatchTasks = [:]
        for batchTask in batchTasksToCancel.values {
            batchTask.cancel()
        }
        clearContextSends(for: connectionGeneration, excluding: openListenLifetimes)
        for id in startingRequests.keys where !openListenIDs.contains(id) {
            startingRequests[id] = true
        }

        drainPendingOutgoingRequests(throwing: failure)

        notificationQueue?.finish()
        notificationQueue = nil
        notificationTask?.cancel()
        notificationTask = nil
        pendingHandshakeListChanged.removeAll()
        handshakeListChangedDrainTask?.cancel()
        handshakeListChangedDrainTask = nil
        notifiedTasks = [:]

        // On graceful EOF, flush any queued out-of-band error replies (e.g. -32700, -32600,
        // empty batch) with a bounded timeout so half-closed peers still receive them.
        if error == nil {
            errorReplyQueue.close()
            if let drainTask = errorReplyQueue.drainTask {
                let timedOut = await Self.waitForTaskDrain(
                    [drainTask], timeout: errorReplyDrainTimeout, stopOnTaskCancellation: true)
                guard run == loopRun, loopOutcome == nil, !Task.isCancelled, !isStopping else { return }
                if timedOut, errorReplyQueue.pendingCount > 0 {
                    logger?.warning(
                        "Timed out draining queued error replies on EOF",
                        metadata: ["pending": "\(errorReplyQueue.pendingCount)"])
                }
            }
        }
        errorReplyQueue.reset()
        refusedRequestOwners.removeAll()

        // Detach any registered or in-flight task observer in a loop until the state
        // settles at `.idle` without further suspension, so an observer registered while
        // `removeObserver` is suspended cannot survive past `loopDidEnd`.
        while true {
            let previousObserver = taskObserverState
            taskObserverState = .idle
            switch previousObserver {
            case .idle:
                break
            case .registering:
                continue
            case .registered(_, let manager, let token):
                if let beforeRemovingTaskObserver { await beforeRemovingTaskObserver() }
                await manager.removeObserver(token)
                guard run == loopRun, loopOutcome == nil, !Task.isCancelled, !isStopping else { return }
                continue
            }
            break
        }

        // Re-drain non-suspending connection state after observer detachment settles
        // at `.idle` so nothing can survive past `loopDidEnd`.
        drainPendingOutgoingRequests(throwing: failure)
        pendingHandshakeListChanged.removeAll()
        handshakeListChangedDrainTask?.cancel()
        handshakeListChangedDrainTask = nil
        notifiedTasks = [:]

        loopDidEnd(run: run, error: error)
    }

    /// Settles ``waitUntilFinished()`` for run `run`: every waiter returns, or throws
    /// `error`. Does nothing when a later start replaced the run, or the loop, ``stop()``
    /// or a failed start already settled it.
    private func loopDidEnd(run: Int, error: (any Swift.Error)?) {
        guard run == loopRun, loopOutcome == nil else { return }
        pendingHandshakeListChanged.removeAll()
        handshakeListChangedDrainTask?.cancel()
        handshakeListChangedDrainTask = nil
        let outcome: Result<Void, any Swift.Error> = error.map { .failure($0) } ?? .success(())
        loopOutcome = outcome
        let waiters = loopWaiters
        loopWaiters = []
        for waiter in waiters {
            waiter.resume(with: outcome)
        }
    }

    /// Hands off to the next queued `stop()` or `start()` call, or ends draining when none remain.
    private func resumeNextStopWaiter() {
        guard !isStopping else {
            isDrainingStopWaiters = false
            return
        }
        if !stopWaiters.isEmpty {
            isDrainingStopWaiters = true
            stopWaiters.removeFirst().resume()
        } else {
            isDrainingStopWaiters = false
        }
    }

    /// Stops the server.
    ///
    /// Open `subscriptions/listen` streams end with their result, as with
    /// ``closeSubscriptions()``, and `stop()` waits for a bounded time until
    /// those results are sent before cancelling stalled sends and closing the
    /// transport. A stream that is still being authorized is refused.
    ///
    /// The server can be started again with
    /// ``start(transport:)``; the next
    /// connection starts from a fresh handshake, with no client info,
    /// capabilities or negotiated protocol version from the previous one.
    ///
    /// A call while another `stop()` is in progress waits until that one has
    /// disconnected the transport. If a new run began before this call resumed
    /// (for example from a `start` queued ahead of it on the same `stop()`), it
    /// stops that run too before returning.
    public func stop() async {
        // A second stop() would find no connection and release the waiters of
        // waitUntilFinished() while the first one is still disconnecting.
        if isStopping || isDrainingStopWaiters {
            var resumedFromQueue = false
            while isStopping || (isDrainingStopWaiters && !resumedFromQueue) {
                resumedFromQueue = false
                await withCheckedContinuation { stopWaiters.append($0) }
                resumedFromQueue = true
            }
            // If the server is already stopped, hand off to the next waiter and return.
            // Otherwise stop the active run before returning.
            if loopOutcome != nil && connection == nil {
                resumeNextStopWaiter()
                return
            }
        }
        isStopping = true
        isDrainingStopWaiters = false
        resetRequestAdmission(keepingOpenListeners: true)
        defer {
            isStopping = false
            resumeNextStopWaiter()
        }
        // Waiters return once the transport is disconnected below, whatever the stream does.
        let stoppedRun = loopRun
        await tearDownConnection()
        loopDidEnd(run: stoppedRun, error: nil)
    }

    /// Waits for `tasks` to finish up to `timeout`; returns `true` if `timeout` elapsed first
    /// (or if `stopOnTaskCancellation` is `true` and the calling task was cancelled). Uses
    /// `ResponseSlot` so an unstructured task stuck in a stalled `send` cannot block indefinitely.
    private static func waitForTaskDrain(
        _ tasks: [Task<Void, Never>],
        timeout: Duration,
        stopOnTaskCancellation: Bool
    ) async -> Bool {
        let slot = ResponseSlot<Bool>()
        let drainTask = Task {
            for task in tasks {
                await task.value
            }
            slot.resolve(.success(false))
        }
        let timerTask = Task {
            do {
                try await Task.sleep(for: timeout)
                slot.resolve(.success(true))
            } catch {
                // Cancelled once the tasks finished draining.
            }
        }
        defer {
            timerTask.cancel()
            drainTask.cancel()
        }
        if stopOnTaskCancellation {
            return (try? await withTaskCancellationHandler {
                try await slot.value()
            } onCancel: {
                slot.resolve(.success(true))
            }) ?? true
        }
        return (try? await slot.value()) ?? true
    }

    /// Tears down the current connection's subscriptions, task observer, in-flight requests,
    /// handshake state, and transport. Called under `isStopping = true` from ``stop()`` and
    /// from ``start(transport:)`` when restarting after a
    /// run whose receive stream ended without ``stop()``.
    private func tearDownConnection() async {
        resetRequestAdmission(keepingOpenListeners: true)
        closeSubscriptions()
        // The handlers resume only once this suspends: closing the
        // transport first loses their results. Bound the wait so a stalled
        // peer whose transport blocks `send` cannot deadlock `stop()`.
        let endingIDs = openedListenRequestIDs.union(listeners.values.map(\.context.requestID))
        let ending = endingIDs.compactMap { listenRequests[$0] }
        if !ending.isEmpty {
            let timedOut = await Self.waitForTaskDrain(
                ending, timeout: listenDrainTimeout, stopOnTaskCancellation: false)
            if timedOut {
                logger?.warning(
                    "Timed out waiting for subscription listeners to drain during teardown",
                    metadata: ["count": "\(endingIDs.count)"])
                for id in endingIDs {
                    if let lifetime = pendingRequestLifetimes[id] {
                        lifetime.cancel()
                        clearContextSends(for: lifetime, generation: connectionGeneration)
                    }
                    pendingRequestTasks[id]?.cancel()
                    listenRequests[id]?.cancel()
                }
            }
        }

        let previousObserver = taskObserverState
        taskObserverState = .idle
        if case .registered(_, let manager, let token) = previousObserver {
            await manager.removeObserver(token)
        }
        notifiedTasks = [:]
        task?.cancel()
        task = nil
        notificationQueue?.finish()
        notificationQueue = nil
        notificationTask?.cancel()
        notificationTask = nil
        errorReplyQueue.reset()
        refusedRequestOwners.removeAll()
        let batchTasksToCancel = activeBatchTasks
        activeBatchTasks = [:]
        for batchTask in batchTasksToCancel.values {
            batchTask.cancel()
        }
        unassociatedRequestMethods = []
        undeclaredCapabilityMethods = []
        clientLogLevel = nil
        toolNameWarnings = ToolNameWarnings()
        warnedToolRegistryGeneration = nil
        toolRegistry.clearListCache()

        // Their responses can no longer be sent. The requests of this
        // connection are not answered from here on, and those whose handler
        // task is not registered yet do not start one.
        let endedGeneration = connectionGeneration
        connectionGeneration += 1
        clearContextSends(for: endedGeneration)
        inFlightListenCount = 0
        listeners = [:]
        listenerCountsByPrincipal = [:]
        let handlerTasks = pendingRequestTasks
        pendingRequestTasks = [:]
        let handlerLifetimes = pendingRequestLifetimes
        pendingRequestLifetimes = [:]
        for lifetime in handlerLifetimes.values { lifetime.cancel() }
        for handler in handlerTasks.values { handler.cancel() }
        startingRequests = [:]
        listenRequests = [:]
        openedListenRequestIDs = []

        // Clear pending requests with errors. A request not registered yet
        // fails when it would register.
        drainPendingOutgoingRequests(throwing: MCPError.connectionClosed)

        // The handshake belongs to the connection: after a restart the next
        // client sends its own `initialize`.
        pendingHandshakeListChanged.removeAll()
        handshakeListChangedDrainTask?.cancel()
        handshakeListChangedDrainTask = nil
        isInitialized = false
        negotiatedCapabilities = nil
        clientInfo = nil
        clientCapabilities = nil
        protocolVersion = nil
        servedStatelessRequest = false
        endingLoop = nil

        // Cleared first: nothing is sent on a transport that is disconnecting.
        let stoppedConnection = connection
        connection = nil
        await stoppedConnection?.disconnect()
    }

    /// Waits until the message handling loop ends, and throws the error it ended with.
    ///
    /// The loop ends normally, and this method returns, when:
    ///
    /// - the transport finishes its receive stream, for example when standard input closes;
    /// - the stream throws ``MCPError/connectionClosed``: the peer closed the connection, as
    ///   when an ``InMemoryTransport``'s peer disconnects or a `NetworkTransport`'s peer
    ///   closes it gracefully;
    /// - ``stop()`` ends it, once the transport is disconnected.
    ///
    /// The HTTP server transports end their stream normally, at ``stop()`` and when the
    /// client ends the session.
    ///
    /// The loop fails, and this method throws, when the stream throws any other error: the
    /// transport failed, for example ``MCPError/transportError(_:)`` when a read from
    /// standard input fails, or when a `NetworkTransport` loses its connection.
    ///
    /// The wait doesn't end when the calling task is cancelled: it lasts until the loop
    /// ends, and after ``stop()`` until the transport is disconnected. To stop the server
    /// when the caller is cancelled, call ``stop()`` from a cancellation handler:
    ///
    /// ```swift
    /// try await withTaskCancellationHandler {
    ///     try await server.waitUntilFinished()
    /// } onCancel: {
    ///     Task { await server.stop() }
    /// }
    /// ```
    ///
    /// Each ``start(transport:)`` begins a run, and a
    /// call waits for the current one: once `start` has begun its run, the outcome of the
    /// run before no longer answers. `start` begins it at once, or, when a ``stop()`` is in
    /// progress, once that `stop()` has disconnected its transport: a call in between gets
    /// the stopped run's outcome. When `start` throws after beginning a run, for example
    /// because ``Transport/connect()`` failed, the run fails with that error; a `start`
    /// that throws because a run is already active leaves that run unaffected. A ``stop()``
    /// while `start` is still connecting ends the run normally, once the transport is
    /// disconnected, and `start` throws.
    ///
    /// Every caller gets the same outcome. A call after the run ended returns or throws at
    /// once, with that run's outcome, until the next `start`; a loop that failed before
    /// ``stop()`` keeps its error. A call before the server was ever started returns at once.
    ///
    /// - Throws: The error the transport's receive stream threw, other than
    ///   ``MCPError/connectionClosed``, or the error
    ///   ``start(transport:)`` threw for this run.
    public func waitUntilFinished() async throws {
        if let loopOutcome { return try loopOutcome.get() }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Swift.Error>) in
            loopWaiters.append(continuation)
        }
    }

    /// Renamed to ``waitUntilFinished()``.
    @available(*, unavailable, renamed: "waitUntilFinished()")
    public func waitUntilCompleted() async throws { fatalError() }

    /// The ``waitUntilFinished()`` calls waiting for the loop to end. Tests wait on it.
    var completionWaiterCount: Int { loopWaiters.count }

    /// The ``stop()`` and `start` calls waiting for the stop in progress. Tests wait on it.
    var stopWaiterCount: Int { stopWaiters.count }

    // MARK: - Request Context

    /// Replaced by the `context` parameter passed to handlers registered with ``setHandler(for:_:)``.
    @available(
        *, unavailable,
        message: "Use the context parameter of the handler: setHandler(for:) { params, context in ... }"
    )
    public static var currentHandlerContext: HandlerContext? { fatalError() }

    /// Whether the server currently has an active run started by `start`.
    var isRunning: Bool { loopOutcome == nil }

    /// Whether the current run is actively tearing down in ``cleanUpAfterLoopEnd(run:error:)``.
    var isEndingLoop: Bool { endingLoop?.run == loopRun }

    /// The transport while the receive loop is active; `nil` once the loop begins
    /// ending (EOF or fatal error), ``stop()`` begins tearing down, or the run has
    /// settled, even before ``stop()`` disconnects it.
    private var activeConnection: (any Transport)? {
        (!isStopping && !isEndingLoop && loopOutcome == nil) ? connection : nil
    }

    // MARK: - Registration

    /// Sets the handler of `method`'s requests, replacing any handler for it, the SDK's
    /// default included.
    ///
    /// When the server was created without explicit `capabilities` (`capabilities: nil`),
    /// registering a handler automatically derives the matching capability (for example
    /// `tools` for `tools/list` or `tools/call`, and `resources.subscribe` for
    /// `resources/subscribe`).
    ///
    /// Handlers for `tools/call`, `prompts/get` and `resources/read` may
    /// return an input-required result (SEP-2322), made with
    /// `inputRequired(_:meta:)`. At 2026-07-28 it goes to the
    /// client, which retries with the responses. For earlier clients the
    /// server sends the input requests itself and calls the handler again
    /// with the responses, calling it at most 10 times, so one handler serves both.
    ///
    /// A handler for `tools/call` replaces the registry of tools added with `addTool`.
    /// On a server with a ``JSONSchemaEngine``, its calls are checked against the tools'
    /// schemas only when it delegates to ``callRegisteredTool(_:context:)``.
    ///
    /// A handler for a method the SDK answers itself (`initialize`, `ping`,
    /// `logging/setLevel`, `subscriptions/listen`, `server/discover`)
    /// replaces the SDK's, whether registered before or after
    /// ``start(transport:)``. Any ``AdmissionCheck`` passed to `Server.init`
    /// still runs before an application `Initialize` handler.
    ///
    /// - Parameters:
    ///   - method: The protocol method type to handle.
    ///   - handler: An asynchronous closure receiving the decoded request
    ///     parameters and ``HandlerContext``, and returning the method's result.
    public func setHandler<M: Method>(
        for method: M.Type,
        _ handler: @escaping @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) {
        warnIfOverridingRegistry(for: M.name)
        installHandler(for: method, handler)
        defaultHandlerMethods.remove(ExactString(M.name))
        if derivesCapabilities {
            deriveCapability(for: M.name)
        } else if M.name == ReadResourceDirectory.name,
            explicitlyDeclaredDirectoryRead,
            capabilities.skills != nil
        {
            capabilities.skills = SkillsExtensionSettings(directoryRead: true)
        }
    }

    private func installHandler<M: Method>(
        for method: M.Type,
        _ handler: @escaping @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) {
        if M.name == ListTools.name {
            typedListToolsHandler =
                handler as? (@Sendable (ListTools.Parameters, HandlerContext) async throws -> ListTools.Result)
        }
        let roundTrips = MRTR.carriers.contains(M.name)
        methodHandlers[ExactString(M.name)] = RequestHandlerBox {
            [weak self] (request: Request<M>, context: HandlerContext) -> Response<M> in
            guard roundTrips, let self else {
                return Response(id: request.id, result: try await handler(request.params, context))
            }
            let result = try await self.serveRoundTrips(
                M.self, request.params, context: context, handler: handler)
            return Response(id: request.id, result: result)
        }
    }

    /// Derives the server capability for an application-registered `method`,
    /// preserving any flags already set on that capability.
    private func deriveCapability(for method: String) {
        ServerCapabilityFeature.derivedFeature(for: method)?.apply(to: &capabilities)
    }

    /// Replaced by ``setHandler(for:_:)``.
    @available(*, unavailable, message: "Use setHandler(for:_:); the handler takes (parameters, context)")
    @discardableResult
    public func withMethodHandler<M: Method>(
        _ type: M.Type,
        handler: @escaping @Sendable (M.Parameters) async throws -> M.Result
    ) -> Self {
        fatalError()
    }

    /// Registers a default handler unless the application registered one.
    /// Does not derive capabilities.
    func registerDefault<M: Method>(
        _ type: M.Type,
        handler: @escaping @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) {
        let name = ExactString(M.name)
        guard methodHandlers[name] == nil || defaultHandlerMethods.contains(name) else { return }
        installHandler(for: type, handler)
        defaultHandlerMethods.insert(name)
    }

    /// Whether an application handler (registered via `setHandler(for:_:)`) is
    /// installed for `method`.
    func hasApplicationHandler<M: Method>(for method: M.Type) -> Bool {
        let key = ExactString(M.name)
        return methodHandlers[key] != nil && !defaultHandlerMethods.contains(key)
    }

    /// Logs a warning about registry configuration, deferring until `start(transport:)`
    /// if no transport logger is attached yet.
    func logRegistryWarning(_ message: String) {
        if let logger {
            logger.warning("\(message)")
        } else if pendingRegistryWarnings.count < 32, !pendingRegistryWarnings.contains(message) {
            pendingRegistryWarnings.append(message)
        }
    }

    /// Emits a list-changed notification when the server is running and declares
    /// the matching `listChanged` capability flag.
    ///
    /// Open 2026-07-28 `subscriptions/listen` streams receive the event
    /// synchronously on the server actor (avoiding races with
    /// ``closeSubscriptions()`` or ``stop()``); initialized handshake connections
    /// receive it in FIFO order through a single tracked per-connection drain task
    /// gated by `negotiatedCapabilities`, `isRunning`, and `connectionGeneration`.
    /// Duplicate pending notifications with the same `method` are coalesced while
    /// preserving FIFO order across distinct methods; a mutation arriving while
    /// a send is already in flight still queues a follow-up notification.
    func emitListChanged<N: Notification>(_ notification: Message<N>) {
        guard isRunning, !isEndingLoop, !isStopping, connection != nil else { return }
        guard let event = SubscriptionEvent(notification) else { return }

        if !listeners.isEmpty, isListChangedDeclared(for: event, in: capabilities) {
            publish(event, to: nil)
        }
        guard isInitialized,
            let negotiatedCapabilities,
            isListChangedDeclared(for: event, in: negotiatedCapabilities)
        else { return }

        guard !pendingHandshakeListChanged.contains(where: { $0.method == notification.method }) else {
            return
        }

        let data: Data
        do {
            data = try encoder.encode(notification)
        } catch {
            logger?.debug(
                "List-changed notification not encoded",
                metadata: ["method": "\(LogRedaction.peerText(notification.method))", "error": "\(LogRedaction.error(error))"])
            return
        }

        pendingHandshakeListChanged.append((method: notification.method, data: data))
        guard handshakeListChangedDrainTask == nil else { return }

        let generation = connectionGeneration
        handshakeListChangedDrainID &+= 1
        let drainID = handshakeListChangedDrainID
        handshakeListChangedDrainTask = Task { [weak self] in
            await self?.drainHandshakeListChanged(generation: generation, drainID: drainID)
        }
    }

    /// Waits for any active handshake `list_changed` drain task to finish.
    func flushHandshakeListChanged() async {
        while let drainTask = handshakeListChangedDrainTask {
            await drainTask.value
        }
    }

    private func isListChangedDeclared(
        for event: SubscriptionEvent,
        in declaredCapabilities: Capabilities
    ) -> Bool {
        switch event {
        case .toolsListChanged: return declaredCapabilities.tools?.listChanged == true
        case .promptsListChanged: return declaredCapabilities.prompts?.listChanged == true
        case .resourcesListChanged: return declaredCapabilities.resources?.listChanged == true
        case .resourceUpdated, .task: return false
        }
    }

    private func drainHandshakeListChanged(generation: Int, drainID: UInt64) async {
        defer {
            if handshakeListChangedDrainID == drainID {
                handshakeListChangedDrainTask = nil
            }
        }
        while !Task.isCancelled,
            isRunning,
            !isEndingLoop,
            !isStopping,
            isInitialized,
            generation == connectionGeneration,
            let connection,
            !pendingHandshakeListChanged.isEmpty
        {
            let next = pendingHandshakeListChanged.removeFirst()
            do {
                try await connection.send(next.data, options: TransportSendOptions(relatedRequestID: nil))
            } catch {
                logger?.debug(
                    "List-changed notification not sent",
                    metadata: ["method": "\(LogRedaction.peerText(next.method))", "error": "\(LogRedaction.error(error))"])
            }
        }
        if handshakeListChangedDrainID == drainID,
            generation == connectionGeneration,
            !isRunning || isEndingLoop || isStopping || !isInitialized
        {
            pendingHandshakeListChanged.removeAll()
        }
    }

    /// Warns when `setHandler(for:_:)` overrides methods backed by a non-empty
    /// high-level registry.
    private func warnIfOverridingRegistry(for method: String) {
        switch method {
        case ListTools.name, CallTool.name:
            if !toolRegistry.isEmpty {
                logRegistryWarning(
                    "setHandler(for: \(method)) overrides high-level tools registered with addTool; read registeredTools or delegate to callRegisteredTool(_:context:) inside your handler."
                )
            }
        case ListPrompts.name, GetPrompt.name:
            if !promptRegistry.isEmpty {
                logRegistryWarning(
                    "setHandler(for: \(method)) overrides high-level prompts registered with addPrompt; read registeredPrompts or delegate to getRegisteredPrompt(_:context:) inside your handler."
                )
            }
        case ListResources.name:
            if resourceRegistry.hasResources {
                logRegistryWarning(
                    "setHandler(for: \(method)) overrides high-level resources registered with addResource; read registeredResources inside your handler."
                )
            }
        case ListResourceTemplates.name:
            if resourceRegistry.hasTemplates {
                logRegistryWarning(
                    "setHandler(for: \(method)) overrides high-level resource templates registered with addResourceTemplate; read registeredResourceTemplates inside your handler."
                )
            }
        case ReadResource.name:
            if resourceRegistry.hasResources || resourceRegistry.hasTemplates {
                logRegistryWarning(
                    "setHandler(for: \(method)) overrides high-level resources registered with addResource/addResourceTemplate; delegate to readRegisteredResource(_:context:) inside your handler."
                )
            }
        case Complete.name:
            if !completionRegistry.isEmpty {
                logRegistryWarning(
                    "setHandler(for: \(method)) overrides high-level completions registered with addCompletion; delegate to completeRegisteredArgument(_:context:) inside your handler."
                )
            }
        default:
            break
        }
    }

    // MARK: - Tasks (SEP-1686, SEP-2663)

    /// Serves tasks with `manager` (SEP-1686, SEP-2663). Call it before `start(transport:)`.
    ///
    /// The server then answers the task methods of each protocol version it
    /// serves, and declares tasks to clients: at 2026-07-28 the
    /// `io.modelcontextprotocol/tasks` extension in `server/discover`. A
    /// `tools/call` handler runs work as a task with
    /// ``HandlerContext/runAsTask(timeToLive:pollInterval:_:)``; which tools may do
    /// so is declared by each tool's `execution.taskSupport` in `tools/list`.
    ///
    /// This always advertises the tasks extension, even when you pass explicit
    /// `capabilities:` to `Server.init`.
    ///
    /// Servers that serve the same clients, such as the per-session servers
    /// of a stateful HTTP transport, should share one manager.
    ///
    /// - Parameter manager: The task manager that runs and stores tasks. Defaults
    ///   to a new ``TaskManager``.
    public func serveTasks(with manager: TaskManager = TaskManager()) {
        precondition(!isRunning, "Call serveTasks(with:) before start(transport:)")
        taskManager = manager
        registerDefault(GetTask.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.serveGetTask(params, context: context)
        }
        registerDefault(UpdateTask.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.serveUpdateTask(params, context: context)
        }
        registerDefault(CancelTask.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.serveCancelTask(params, context: context)
        }
        registerDefault(GetTaskPayload.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.serveTaskPayload(params, context: context)
        }
        registerDefault(ListTasks.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.serveListTasks(params, context: context)
        }
    }

    /// The manager, the caller and the task generation of a task request.
    private func taskRequest(
        _ method: String, context: HandlerContext
    ) throws -> (TaskManager, HandlerContext, TaskGeneration) {
        guard let manager = taskManager, let generation = context.profile?.taskGeneration else {
            throw MCPError.methodNotFound("\(method) is not available at this protocol version")
        }
        return (manager, context, generation)
    }

    private static func unknownTask(_ id: String) -> MCPError {
        .invalidParams("Unknown task: \(MCPRequestHeaders.sanitized(id))")
    }

    private func serveGetTask(_ params: GetTask.Parameters, context: HandlerContext) async throws -> TaskSnapshot {
        let (manager, context, generation) = try taskRequest(GetTask.name, context: context)
        guard let record = try await manager.lookup(params.taskID, context: context, generation: generation) else {
            throw Self.unknownTask(params.taskID)
        }
        return record.snapshot(detailed: generation == .v2)
    }

    private func serveUpdateTask(_ params: UpdateTask.Parameters, context: HandlerContext) async throws -> UpdateTask.Result {
        let (manager, context, generation) = try taskRequest(UpdateTask.name, context: context)
        guard generation == .v2 else {
            throw MCPError.methodNotFound("\(UpdateTask.name) is not available at this protocol version")
        }
        guard try await manager.lookup(params.taskID, context: context, generation: generation) != nil else {
            throw Self.unknownTask(params.taskID)
        }
        try await manager.submit(params.taskID, params.inputResponses)
        return UpdateTask.Result()
    }

    private func serveCancelTask(
        _ params: CancelTask.Parameters, context: HandlerContext
    ) async throws -> CancelTask.Result {
        let (manager, context, generation) = try taskRequest(CancelTask.name, context: context)
        guard let record = try await manager.lookup(params.taskID, context: context, generation: generation) else {
            throw Self.unknownTask(params.taskID)
        }
        switch generation {
        case .v2:
            if let cancelled = try await manager.cancel(id: record.id), !cancelled.status.isTerminal {
                throw MCPError.internalError("The task changed concurrently and could not be updated")
            }
            return CancelTask.Result()
        case .v1:
            guard !record.status.isTerminal else {
                throw MCPError.invalidParams("The task is already \(record.snapshot(detailed: false).status)")
            }
            guard let cancelled = try await manager.cancel(id: record.id) else {
                throw Self.unknownTask(params.taskID)
            }
            guard cancelled.status.isTerminal else {
                throw MCPError.internalError("The task changed concurrently and could not be updated")
            }
            return CancelTask.Result(task: cancelled.snapshot(detailed: false))
        }
    }

    /// Waits for a task to finish and returns the result of its request
    /// (`tasks/result`, 2025-11-25).
    ///
    /// Until then it sends the task's input requests to the client on this
    /// request's stream, with related-task metadata, and records the answers.
    /// A request the client fails fails the call waiting for it; one not
    /// answered because this request or the connection ended (including
    /// ``stop()``) is sent again by the next `tasks/result`.
    private func serveTaskPayload(_ params: GetTaskPayload.Parameters, context: HandlerContext) async throws -> Value {
        let (manager, context, generation) = try taskRequest(GetTaskPayload.name, context: context)
        guard generation == .v1 else {
            throw MCPError.methodNotFound("\(GetTaskPayload.name) is not available at this protocol version")
        }
        guard var record = try await manager.lookup(params.taskID, context: context, generation: .v1) else {
            throw Self.unknownTask(params.taskID)
        }
        while !record.status.isTerminal {
            try Task.checkCancellation()
            let input = await manager.claimInput(record.id)
            if input.isEmpty {
                try await manager.waitForChange(record.id, from: record, timeout: .seconds(30))
            } else {
                // Fulfill and monitor each claimed key independently so withdrawing one
                // input request cancels only that request without losing or re-sending siblings.
                let id = record.id
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for (key, request) in input {
                        group.addTask {
                            try await self.deliverTaskInput(
                                key: key,
                                request: request,
                                taskID: id,
                                manager: manager,
                                context: context
                            )
                        }
                    }
                    do {
                        try await group.waitForAll()
                    } catch {
                        group.cancelAll()
                        throw error
                    }
                }
            }
            guard let next = try await manager.lookup(record.id, context: context, generation: .v1) else {
                throw Self.unknownTask(params.taskID)
            }
            record = next
        }
        switch record.status {
        case .completed:
            guard case .object(var result)? = record.result else {
                throw MCPError.internalError("The task has no result")
            }
            var meta = result["_meta"]?.objectValue ?? [:]
            meta[MetaKey.relatedTask] = ["taskId": .string(record.id)]
            result["_meta"] = .object(meta)
            return .object(result)
        case .failed:
            throw record.error ?? MCPError.internalError("The task failed")
        default:
            throw MCPError.internalError("The task was cancelled")
        }
    }

    /// Delivers a single claimed task input request on the `tasks/result` stream,
    /// racing it against task completion or withdrawal of `key` and submitting
    /// its response immediately on arrival.
    private func deliverTaskInput(
        key: String,
        request: InputRequest,
        taskID: String,
        manager: TaskManager,
        context: HandlerContext
    ) async throws {
        let exactKey = ExactString(key)
        let response: InputResponse?
        do {
            response = try await withThrowingTaskGroup(of: InputResponse?.self) { group in
                group.addTask {
                    try await self.fulfill(request, relatedTask: taskID, context: context)
                }
                group.addTask {
                    try await manager.waitUntilFinishedOrInputWithdrawn(taskID, keys: [exactKey])
                    return nil
                }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
        } catch let error as MCPError
            where !Task.isCancelled && activeConnection != nil && !Self.isConnectionFailure(error)
        {
            await manager.failInput(taskID, [key], error)
            return
        } catch {
            await manager.releaseInput(taskID, [key])
            throw error
        }

        guard let response else {
            await manager.releaseInput(taskID, [key])
            return
        }

        do {
            try await manager.submit(taskID, [key: response])
        } catch let error as MCPError where error.code == .invalidParams {
            await manager.failInput(taskID, [key], error)
        } catch {
            await manager.releaseInput(taskID, [key])
            throw error
        }
    }

    /// The caller's tasks (`tasks/list`, 2025-11-25), oldest first, 100 a
    /// page. Served only when tasks are bound to principals.
    private func serveListTasks(
        _ params: ListTasks.Parameters, context: HandlerContext
    ) async throws -> ListTasks.Result {
        let (manager, context, generation) = try taskRequest(ListTasks.name, context: context)
        guard generation == .v1, manager.bindsPrincipals else {
            throw MCPError.methodNotFound("\(ListTasks.name) is not available")
        }
        let (page, next) = try await manager.listPage(
            context: context, generation: .v1, cursor: params.cursor, limit: Self.taskPageSize)
        return ListTasks.Result(tasks: page.map { $0.snapshot(detailed: false) }, nextCursor: next)
    }

    private static let taskPageSize = 100

    /// Decides how a `tools/call` may run as a task, before its handler runs.
    ///
    /// - Throws: -32021 at 2026-07-28 for a tool that requires tasks and a
    ///   client that did not declare them; -32601 at 2025-11-25 for an
    ///   augmentation the tool does not allow, or none for a tool that
    ///   requires it.
    private func taskRuntime(
        for request: Request<AnyMethod>, context: HandlerContext, manager: TaskManager,
        connectionGeneration: Int, listing: inout ToolListing?
    ) async throws -> TaskRuntime? {
        guard let generation = context.profile?.taskGeneration else { return nil }
        let params = request.params.objectValue
        let name = params?["name"]?.stringValue ?? ""
        let support =
            try await toolInfo(named: name, context: context, request: request, listing: &listing)?.taskSupport
            ?? .forbidden
        switch generation {
        case .v2:
            let declared = context.clientCapabilities?.declaresTasksExtension == true
            if support == .required, !declared {
                throw MCPError.missingRequiredClientCapabilities(
                    .init(extensions: [ExtensionID.tasks: [:]]),
                    message: "The tool runs only as a task: declare the \(ExtensionID.tasks) extension")
            }
            return TaskRuntime(
                manager: manager, generation: .v2, accepted: declared && support != .forbidden,
                requestedTTL: nil, support: support)
        case .v1:
            let task = params?["task"]
            let augmented = task != nil && task != .null
            if augmented, support == .forbidden {
                throw MCPError.methodNotFound("The tool does not run as a task")
            }
            if !augmented, support == .required {
                throw MCPError.methodNotFound("The tool runs only as a task")
            }
            let requested = task.flatMap { try? TaskMetadata(decoding: $0) }?.timeToLive
            var runtime = TaskRuntime(
                manager: manager, generation: .v1, accepted: augmented, requestedTTL: requested, support: support)
            if manager.configuration.sendsStatusNotifications {
                runtime.created = { [weak self, weak manager] record in
                    guard let self, let manager else { return }
                    await self.trackTask(record, generation: connectionGeneration, manager: manager)
                }
            }
            return runtime
        }
    }

    /// Starts observing the task manager's changes, once.
    func observeTasks(_ manager: TaskManager) async {
        guard !isStopping, !isEndingLoop, connection != nil, taskManager === manager else { return }
        let generation = connectionGeneration
        while true {
            switch taskObserverState {
            case .registered(let registeredGeneration, let registeredManager, _)
                where registeredGeneration == generation && registeredManager === manager:
                return
            case .registering(_, let activeGeneration, let activeManager, let task)
                where activeGeneration == generation && activeManager === manager:
                taskObserverWaiters += 1
                defer { taskObserverWaiters -= 1 }
                await task.value
                return
            case .registered(_, let previousManager, let previousToken):
                taskObserverState = .idle
                await previousManager.removeObserver(previousToken)
                guard !isStopping, !isEndingLoop, connection != nil, generation == connectionGeneration,
                    taskManager === manager
                else {
                    return
                }
            case .idle, .registering:
                nextTaskObserverAttempt += 1
                let attempt = nextTaskObserverAttempt
                let registration = Task { [weak self] in
                    guard let self else { return }
                    await self.registerTaskObserver(manager, generation: generation, attempt: attempt)
                }
                taskObserverState = .registering(
                    attempt: attempt, generation: generation, manager: manager, task: registration)
                await registration.value
                return
            }
        }
    }

    private func registerTaskObserver(_ manager: TaskManager, generation: Int, attempt: Int) async {
        func isCurrentAttempt() -> Bool {
            guard !isStopping, !isEndingLoop, connection != nil, generation == connectionGeneration,
                taskManager === manager,
                case .registering(let currentAttempt, _, _, _) = taskObserverState, currentAttempt == attempt
            else { return false }
            return true
        }
        func clearIfCurrent() {
            if case .registering(let currentAttempt, _, _, _) = taskObserverState, currentAttempt == attempt {
                taskObserverState = .idle
            }
        }
        if let beforeAddingTaskObserver { await beforeAddingTaskObserver() }
        guard isCurrentAttempt() else {
            clearIfCurrent()
            return
        }
        let token = await manager.addObserver { [weak self, weak manager] record in
            guard let self, let manager else { return }
            await self.taskChanged(record, generation: generation, manager: manager)
        }
        guard isCurrentAttempt() else {
            clearIfCurrent()
            await manager.removeObserver(token)
            return
        }
        taskObserverState = .registered(generation: generation, manager: manager, token: token)
    }

    /// Records a 2025-11-25 task this server created, for status notifications.
    private func trackTask(_ record: TaskRecord, generation: Int, manager: TaskManager) async {
        guard !Task.isCancelled, !isStopping, activeConnection != nil,
            generation == connectionGeneration, taskManager === manager
        else { return }
        // A task that expired before it finished sends no last change:
        // forget it here.
        let now = Date()
        notifiedTasks = notifiedTasks.filter { $0.value.expiresAt.map { $0 > now } ?? true }
        notifiedTasks[record.id] = (record.snapshot(detailed: false).status, record.expiresAt)
        await observeTasks(manager)
        if Task.isCancelled, generation == connectionGeneration {
            notifiedTasks[record.id] = nil
        }
    }

    /// The number of 2025-11-25 tasks tracked for status notifications.
    func trackedTaskCount() -> Int {
        notifiedTasks.count
    }

    /// Sends a task's change: `notifications/tasks/status` on the connection
    /// for a 2025-11-25 task this server created, `notifications/tasks` on
    /// the listen streams that name a 2026-07-28 task.
    private func taskChanged(_ record: TaskRecord, generation: Int, manager: TaskManager) async {
        guard !isStopping, !isEndingLoop, generation == connectionGeneration, taskManager === manager else { return }
        switch record.generation {
        case .v1:
            guard let last = notifiedTasks[record.id]?.status else { return }
            let snapshot = record.snapshot(detailed: false)
            guard snapshot.status != last else { return }
            notifiedTasks[record.id] = snapshot.status.isTerminal ? nil : (snapshot.status, record.expiresAt)
            guard isInitialized, let connection = activeConnection,
                let data = try? encoder.encode(TaskStatusNotification.message(snapshot))
            else { return }
            try? await connection.send(data)
        case .v2:
            guard listeners.values.contains(where: { $0.tasks.contains(ExactString(record.id)) }),
                let snapshot = try? Value(encoding: record.snapshot(detailed: true))
            else { return }
            publish(.task(id: record.id, snapshot: snapshot), to: nil)
        }
    }

    /// The tasks of `ids` the caller of `context` may see at 2026-07-28.
    private func visibleTasks(_ ids: [String], context: HandlerContext) async throws -> [String]? {
        guard let manager = taskManager else { return nil }
        var visible: [String] = []
        for id in ids where try await manager.lookup(id, context: context, generation: .v2) != nil {
            visible.append(id)
        }
        return visible.isEmpty ? nil : visible
    }

    /// The capabilities to declare at `version`, with the task
    /// capabilities the SDK derives.
    private func advertisedCapabilities(for version: String?) -> Capabilities {
        var advertised = capabilities
        guard let manager = taskManager else { return advertised }
        switch version.map(Version.profile(for:))?.taskGeneration {
        case .v2?:
            var extensions = advertised.extensions ?? [:]
            if extensions[ExtensionID.tasks] == nil { extensions[ExtensionID.tasks] = [:] }
            advertised.extensions = extensions
            advertised.tasks = nil
        case .v1?:
            if advertised.tasks == nil {
                // `list` only with principals: unbound tasks must not be listed.
                advertised.tasks = .init(
                    list: manager.bindsPrincipals ? .init() : nil, cancel: .init(),
                    requests: .init(tools: .init(call: .init())))
            }
        case nil:
            advertised.tasks = nil
        }
        return advertised
    }

    // MARK: - Skills (SEP-2640)

    func installSkills(_ catalog: some SkillCatalog, listInResources: Bool) {
        installResourceSource(
            .init(
                key: .skills, lists: listInResources,
                read: { uri, context in try await catalog.readResource(uri: uri, context: context) },
                list: { cursor, context in try await catalog.listResources(cursor: cursor, context: context) }))
        let directoryReadKey = ExactString(ReadResourceDirectory.name)
        let hasAppDirectoryHandler =
            methodHandlers[directoryReadKey] != nil && !defaultHandlerMethods.contains(directoryReadKey)
        let preservesAppDirectoryRead =
            hasAppDirectoryHandler && (derivesCapabilities || explicitlyDeclaredDirectoryRead)
        let directoryRead = catalog.supportsDirectoryRead || preservesAppDirectoryRead
        capabilities.skills = SkillsExtensionSettings(directoryRead: directoryRead ? true : nil)
        registerDefault(ListSkills.self) { params, context in
            try await catalog.listSkills(cursor: params.cursor, context: context)
        }
        registerDefault(GetSkill.self) { params, context in
            guard let skill = try await catalog.skill(uri: params.uri, context: context) else {
                throw MCPError.invalidParams("Not a skill: \(MCPRequestHeaders.sanitized(params.uri))")
            }
            return GetSkill.Result(skill: skill)
        }
        if catalog.supportsDirectoryRead {
            registerDefault(ReadResourceDirectory.self) { params, context in
                guard let result = try await catalog.readDirectory(
                    uri: params.uri, cursor: params.cursor, context: context)
                else {
                    throw MCPError.invalidParams("Not a directory: \(MCPRequestHeaders.sanitized(params.uri))")
                }
                return result
            }
        } else if defaultHandlerMethods.remove(directoryReadKey) != nil {
            methodHandlers.removeValue(forKey: directoryReadKey)
        }
    }

    // MARK: - MCP Apps (SEP-1865)

    func installAppResources(_ catalog: AppResourceCatalog, listInResources: Bool) {
        installResourceSource(
            .init(
                key: .apps, lists: listInResources, read: { uri, _ in catalog.read(uri: uri) },
                list: { cursor, _ in try catalog.list(cursor: cursor) }))
        var extensions = capabilities.extensions ?? [:]
        extensions[ExtensionID.ui] = [:]
        capabilities.extensions = extensions
    }

    /// Adds `source`, or replaces the source with its key, and declares the
    /// `resources` capability.
    private func installResourceSource(_ source: BuiltInResourceSource) {
        builtInResourceSources = builtInResourceSources.installing(source)
        if capabilities.resources == nil { capabilities.resources = .init() }
        // Built-in resources are read before these; install fallbacks only when
        // neither an application handler nor the resource registry installed one.
        if methodHandlers[ExactString(ReadResource.name)] == nil {
            registerDefault(ReadResource.self) { params, _ in
                throw MCPError.resourceNotFound(uri: params.uri)
            }
        }
        if methodHandlers[ExactString(ListResources.name)] == nil {
            registerDefault(ListResources.self) { _, _ in ListResources.Result(resources: []) }
        }
    }

    // MARK: - Multi round-trip requests (SEP-2322)

    /// Runs a handler that may ask for input: verifies and seals
    /// `requestState` at 2026-07-28, and fulfills input requests itself for
    /// earlier clients.
    private nonisolated func serveRoundTrips<M: Method>(
        _: M.Type, _ params: M.Parameters, context: HandlerContext,
        handler: @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) async throws -> M.Result {
        guard var params = params as? any InputRespondingParameters else {
            return try await handler(params, context)
        }

        // Computed once: the arguments do not change between rounds.
        let original = params
        var cachedBinding: RequestStateBoundary.Binding?
        func binding() -> RequestStateBoundary.Binding {
            if let cachedBinding { return cachedBinding }
            let (target, arguments) = original.stateBinding
            let computed = RequestStateBoundary.binding(target: target, arguments: arguments)
            cachedBinding = computed
            return computed
        }

        if context.isStateless {
            if let token = params.requestState, let boundary = requestStateBoundary {
                do {
                    let verified = try await boundary.unseal(
                        token, method: M.name, binding: binding, context: context)
                    if let consume = boundary.protection.consume {
                        let fresh: Bool
                        do {
                            fresh = try await consume(verified.tokenID, verified.expiry)
                        } catch let error as CancellationError {
                            throw error
                        } catch {
                            // Not a replay: the check could not be made.
                            await logger?.error(
                                "requestState replay check failed",
                                metadata: ["method": "\(M.name)", "error": "\(LogRedaction.error(error))"])
                            throw MCPError.internalError("Could not check requestState")
                        }
                        if !fresh { throw InvalidRequestStateError("replayed") }
                    }
                    params = params.retrying(inputResponses: params.inputResponses, requestState: verified.state)
                } catch let error as MCPError {
                    throw error
                } catch let error as CancellationError {
                    throw error
                } catch {
                    let reason = (error as? InvalidRequestStateError).map { LogRedaction.peerText($0.reason, limit: 256) }
                        ?? LogRedaction.error(error)
                    await logger?.warning(
                        "requestState rejected",
                        metadata: ["method": "\(M.name)", "reason": "\(reason)"])
                    throw RequestStateBoundary.rejection
                }
            }
        } else if params.inputResponses != nil || params.requestState != nil {
            // Not part of the protocol before 2026-07-28: only the bridge below sets them.
            params = params.retrying(inputResponses: nil, requestState: nil)
        }

        var round = 1
        var stateOnlyDelay = MRTR.stateOnlyInitialDelay
        while true {
            try Task.checkCancellation()
            var roundContext = context
            roundContext.inputResponses = params.inputResponses
            roundContext.requestState = params.requestState
            let result = try await handler(params as! M.Parameters, roundContext)
            guard var asking = result as? any InputRequiringResult else { return result }
            if asking.isInputRequired, asking.hasContent {
                await logger?.error("Handler returned both content and input requests", metadata: ["method": "\(M.name)"])
                throw MCPError.internalError(
                    "Server bug: result has both content and inputRequests or requestState")
            }
            guard asking.isInputRequired else { return result }
            // An empty `inputRequests` asks for nothing, so the retry would be the same request.
            if asking.inputRequests?.isEmpty != false, asking.requestState == nil {
                throw MCPError.internalError("Server bug: input-required result without inputRequests or requestState")
            }

            if context.isStateless {
                try Self.checkInputRequests(
                    asking.inputRequests ?? [:], method: M.name, declared: context.clientCapabilities)
                if let state = asking.requestState, let boundary = requestStateBoundary {
                    do {
                        asking.requestState = try await boundary.seal(
                            state, method: M.name, binding: binding(), context: context)
                    } catch let error as MCPError {
                        throw error
                    } catch let error as CancellationError {
                        throw error
                    } catch {
                        await logger?.error(
                            "requestState seal failed",
                            metadata: ["method": "\(M.name)", "error": "\(LogRedaction.error(error))"])
                        throw MCPError.internalError("Could not seal requestState")
                    }
                }
                return asking as! M.Result
            }

            guard round < MRTR.maxRounds else {
                throw MCPError.internalError(
                    "\(M.name) asked for input \(MRTR.maxRounds) times")
            }
            let requests = asking.inputRequests ?? [:]
            if requests.isEmpty {
                // Only state: the handler is not done yet. Wait as a
                // 2026-07-28 client would before the next round.
                try await Task.sleep(for: stateOnlyDelay)
                stateOnlyDelay = min(stateOnlyDelay * 2, MRTR.stateOnlyMaximumDelay)
            } else {
                stateOnlyDelay = MRTR.stateOnlyInitialDelay
                // As at 2026-07-28, whatever `strict` says. A sessionless
                // request carries no capabilities: the client answers.
                let sessionless = await isSessionless
                try Self.checkInputRequests(
                    requests, method: M.name, declared: context.clientCapabilities,
                    checkingCapabilities: context.clientCapabilities != nil || !sessionless)
            }
            let responses = try await fulfill(requests, context: context)
            params = params.retrying(
                inputResponses: responses.isEmpty ? nil : responses, requestState: asking.requestState)
            round += 1
        }
    }

    /// Checks input requests before they go to the client.
    ///
    /// Throws -32603 when a sampling request breaks the message rules for
    /// tools, which is a server bug, and -32021 when the requests need
    /// capabilities the client did not declare. `checkingCapabilities: false`
    /// skips the second check, for a sessionless client whose capabilities
    /// are unknown.
    static func checkInputRequests(
        _ requests: [String: InputRequest], method: String, declared: Client.Capabilities?,
        checkingCapabilities: Bool = true
    ) throws {
        for (key, request) in requests.sorted(by: { $0.key < $1.key }) {
            if case .sampling(let params) = request, let problem = params.toolMessageProblem() {
                throw MCPError.internalError("Server bug: input request \(key) of \(method): \(problem)")
            }
        }
        guard checkingCapabilities else { return }
        var missing = Client.Capabilities()
        var methods: Set<String> = []
        for request in requests.values where !request.isSupported(by: declared ?? .init()) {
            request.require(in: &missing)
            methods.insert(request.method)
        }
        guard !methods.isEmpty else { return }
        throw MCPError.missingRequiredClientCapabilities(
            missing,
            message: "\(method) needs client capabilities for \(methods.sorted().joined(separator: ", "))")
    }

    /// Sends input requests to a client before 2026-07-28, concurrently.
    /// Cancelling the calling task cancels the requests still outstanding.
    /// `relatedTask` adds related-task metadata to each request.
    private func fulfill(
        _ requests: [String: InputRequest],
        relatedTask: String? = nil,
        context: HandlerContext? = nil
    ) async throws -> [String: InputResponse] {
        try await withThrowingTaskGroup(of: (String, InputResponse).self) { group in
            for (key, request) in requests {
                group.addTask { (key, try await self.fulfill(request, relatedTask: relatedTask, context: context)) }
            }
            var responses: [String: InputResponse] = [:]
            for try await (key, response) in group {
                responses[key] = response
            }
            return responses
        }
    }

    private static func stampingRelatedTask(_ relatedTask: String?, onto meta: Metadata?) -> Metadata? {
        guard let relatedTask else { return meta }
        var combined = meta ?? Metadata()
        combined.relatedTaskID = relatedTask
        return combined
    }

    private static func stampingRelatedTask(_ relatedTask: String?, onto raw: Value) -> (Value, Metadata?) {
        guard let relatedTask else { return (raw, nil) }
        var object: [String: Value]
        switch raw {
        case .object(let fields): object = fields
        case .null: object = [:]
        default:
            var meta = Metadata()
            meta.relatedTaskID = relatedTask
            return (raw, meta)
        }
        var meta = (object["_meta"]?.objectValue).map { Metadata(fields: $0) } ?? Metadata()
        meta.relatedTaskID = relatedTask
        object["_meta"] = .object(meta.fields)
        return (.object(object), nil)
    }

    private func fulfill(
        _ request: InputRequest,
        relatedTask: String?,
        context: HandlerContext?
    ) async throws -> InputResponse {
        switch request {
        case .elicitation(var params):
            var fallbackMeta: Metadata?
            switch params {
            case .form(var form):
                form.meta = Self.stampingRelatedTask(relatedTask, onto: form.meta)
                params = .form(form)
            case .url(var url):
                url.meta = Self.stampingRelatedTask(relatedTask, onto: url.meta)
                params = .url(url)
            case .unknown(let mode, let raw):
                let (stamped, fallback) = Self.stampingRelatedTask(relatedTask, onto: raw)
                params = .unknown(mode: mode, stamped)
                fallbackMeta = fallback
            }
            return .elicitation(
                try await ask(CreateElicitation.request(params, meta: fallbackMeta), context: context))
        case .sampling(var params):
            params.meta = Self.stampingRelatedTask(relatedTask, onto: params.meta)
            return .sampling(try await ask(CreateSamplingMessage.request(params), context: context))
        case .listRoots(let requestMeta):
            let combined = Self.stampingRelatedTask(relatedTask, onto: requestMeta)
            return .roots(try await ask(ListRoots.request(meta: combined), context: context))
        case .unknown(let method, let params):
            let (stamped, fallback) = Self.stampingRelatedTask(relatedTask, onto: params)
            return .unknown(
                try await ask(
                    Request<UnknownInputRequest>(method: method, params: stamped, meta: fallback),
                    context: context))
        }
    }

    /// A bridged input request of a method the SDK does not know: its
    /// result is kept as received.
    private enum UnknownInputRequest: Method {
        static var name: String { "" }
        typealias Parameters = Value
        typealias Result = Value
    }

    /// Sends one bridged request to the client. A client error fails the
    /// carrier with -32603; a failure of the connection is thrown as it is;
    /// cancellation withdraws the request.
    private func ask<M: Method>(_ request: Request<M>, context: HandlerContext? = nil) async throws -> M.Result {
        try Task.checkCancellation()
        try context?.lifetime.check()
        let relatedRequestID = context?.requestID
        let lifetime = context?.lifetime
        let task = try send(request, context: context)
        do {
            return try await result(
                of: task, withdrawing: request.id, relatedTo: relatedRequestID, lifetime: lifetime,
                reason: "The request that needed this input was cancelled")
        } catch let error as MCPError where !Self.isConnectionFailure(error) {
            throw MCPError.internalError("The client failed \(request.method): \(error.localizedDescription)")
        }
    }

    /// Sends a request to the client and waits for its result. Cancelling the
    /// caller withdraws the request: the client gets `notifications/cancelled`.
    private func sendAndAwait<M: Method>(
        _ request: Request<M>,
        context: HandlerContext? = nil,
        cancellationReason: String
    ) async throws -> M.Result {
        try Task.checkCancellation()
        try context?.lifetime.check()
        let relatedRequestID = context?.requestID
        let lifetime = context?.lifetime
        return try await result(
            of: send(request, context: context), withdrawing: request.id, relatedTo: relatedRequestID,
            lifetime: lifetime, reason: cancellationReason)
    }

    /// Waits for the result of the request `id` names; cancelling the caller
    /// withdraws the request. `relatedRequestID` is the client request the
    /// request was sent for, as `send(_:)` routes it: the withdrawal takes the
    /// same route, whichever task cancels the caller.
    func result<R: Sendable>(
        of task: Task<R, Error>,
        withdrawing id: ID,
        relatedTo relatedRequestID: ID?,
        lifetime: RequestLifetime? = nil,
        reason: String
    ) async throws -> R {
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task {
                    await self.withdraw(
                        id, relatedTo: relatedRequestID, lifetime: lifetime, reason: reason)
                }
            }
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    /// Withdrawn server-to-client requests waiting for their initial send to finish (for tests).
    var pendingWithdrawalCount: Int {
        outgoingRequestPhases.values.reduce(into: 0) { count, phase in
            if case .withdrawnWhileSending = phase { count += 1 }
        }
    }

    /// Server-to-client requests created by `send(_:)` and not yet registered (for tests).
    var unsentRequestCount: Int {
        outgoingRequestPhases.values.reduce(into: 0) { count, phase in
            if case .unsent = phase { count += 1 }
        }
    }

    /// Installs a test hook that runs just before `send(_:)` registers a request.
    func setBeforeRegisteringOutgoingRequest(_ hook: (@Sendable () async -> Void)?) {
        beforeRegisteringOutgoingRequest = hook
    }

    /// Installs a test hook before the task observer is registered.
    func setBeforeAddingTaskObserver(_ hook: (@Sendable () async -> Void)?) {
        beforeAddingTaskObserver = hook
    }

    /// Installs a test hook before the task observer is removed during loop-end teardown.
    func setBeforeRemovingTaskObserver(_ hook: (@Sendable () async -> Void)?) {
        beforeRemovingTaskObserver = hook
    }

    /// Whether `error` is local or the transport's, not the client's answer.
    private static func isConnectionFailure(_ error: MCPError) -> Bool {
        switch error {
        case .connectionClosed, .transportError, .notConnected, .requestFinished: return true
        default: return false
        }
    }

    /// The `reason` of the `notifications/cancelled` that withdraws a request
    /// whose caller was cancelled.
    private static let stoppedWaitingReason = "The server stopped waiting for the response"

    /// Ends a request to the client whose caller was cancelled, and tells the
    /// client. A request not sent yet is not sent at all; one whose initial
    /// `connection.send` is still in flight is withdrawn once that send
    /// finishes. The awaiting caller resumes only after the withdrawal send
    /// returns, so a handler catching `CancellationError` cannot close the
    /// parent stream first. The notification goes with `relatedRequestID`, the
    /// route of the request it withdraws.
    private func withdraw(
        _ id: ID,
        relatedTo relatedRequestID: ID?,
        lifetime: RequestLifetime?,
        reason: String
    ) async {
        defer { completedWithdrawalCount += 1 }
        guard let pending = removePendingResponse(id: id)?.pending else {
            if case .unsent = outgoingRequestPhases[id] {
                outgoingRequestPhases.removeValue(forKey: id)
            }
            return
        }
        if case .sending = outgoingRequestPhases[id] {
            outgoingRequestPhases[id] = .withdrawnWhileSending(
                pending: pending, relatedRequestID: relatedRequestID, lifetime: lifetime, reason: reason)
            return
        }
        defer { pending.resume(throwing: CancellationError()) }
        guard let connection = activeConnection else { return }
        await sendWithdrawal(
            id: id, relatedTo: relatedRequestID, lifetime: lifetime, reason: reason, on: connection,
            generation: connectionGeneration)
    }

    /// Sends `notifications/cancelled` for `id` on `connection`, logging any
    /// send failure at debug level.
    private func sendWithdrawal(
        id: ID,
        relatedTo relatedRequestID: ID?,
        lifetime: RequestLifetime?,
        reason: String?,
        on connection: any Transport,
        generation: Int
    ) async {
        if let lifetime {
            beginContextSend(for: lifetime, generation: generation)
        }
        defer {
            if let lifetime {
                endContextSend(for: lifetime, generation: generation)
            }
        }
        do {
            let cancelled = CancelledNotification.message(.init(requestID: id, reason: reason))
            try await connection.send(
                encoder.encode(cancelled), options: TransportSendOptions(relatedRequestID: relatedRequestID))
        } catch {
            logger?.debug(
                "Withdrawal not sent",
                metadata: ["requestId": "\(LogRedaction.peerID(id))", "error": "\(LogRedaction.error(error))"])
        }
    }

    /// Adds a handler for `notification`; handlers of one notification run in the order added.
    ///
    /// - Parameters:
    ///   - notification: The notification type to observe.
    ///   - handler: An asynchronous closure invoked whenever a matching notification arrives.
    /// - Returns: A ``NotificationHandlerRegistration`` that removes the handler when cancelled.
    @discardableResult
    public func addNotificationHandler<N: Notification>(
        for notification: N.Type,
        _ handler: @escaping @Sendable (Message<N>) async throws -> Void
    ) -> NotificationHandlerRegistration {
        let key = ExactString(N.name)
        nextNotificationHandlerID += 1
        let id = nextNotificationHandlerID
        notificationHandlers[key, default: []].append((id: id, box: NotificationHandlerBox(handler)))
        return NotificationHandlerRegistration { [weak self] in
            await self?.removeNotificationHandler(for: key, id: id)
        }
    }

    private func removeNotificationHandler(for key: ExactString, id: Int) {
        guard var entries = notificationHandlers[key] else { return }
        entries.removeAll { $0.id == id }
        if entries.isEmpty {
            notificationHandlers.removeValue(forKey: key)
        } else {
            notificationHandlers[key] = entries
        }
    }

    /// Replaced by ``addNotificationHandler(for:_:)``.
    @available(*, unavailable, message: "Use addNotificationHandler(for:_:), which returns a registration")
    @discardableResult
    public func onNotification<N: Notification>(
        _ type: N.Type,
        handler: @escaping @Sendable (Message<N>) async throws -> Void
    ) -> Self {
        fatalError()
    }

    // MARK: - Sending

    /// Removed in 1.0: a handler's return value is the response.
    @available(*, unavailable, message: "Return the result from the request handler; the server sends the response")
    public func send<M: Method>(_ response: Response<M>) async throws { fatalError() }

    /// Send a response to a request.
    ///
    /// - Throws: ``MCPError/notConnected`` when the server is not started, or
    ///   the error of encoding or sending the response.
    func sendResponse<M: Method>(_ response: Response<M>) async throws {
        guard let connection = connection else {
            throw MCPError.notConnected
        }

        let responseData = try encoder.encode(response)
        try await connection.send(responseData)
    }

    private func sendEncodedResponse(_ responseData: Data) async throws {
        guard let connection = connection else {
            throw MCPError.notConnected
        }

        try await connection.send(responseData)
    }

    /// Admits and spawns a handler task for an incoming request.
    private func dispatchIncomingRequest(
        _ request: AnyRequest, rawData: Data, paramsMaterialized: Bool, generation: Int
    ) {
        guard admit(request.id) else {
            enqueueErrorReply(
                BatchReply.response(
                    AnyMethod.response(
                        id: request.id, error: .invalidRequest(Self.inProgress(request.id)))),
                generation: generation,
                requestID: request.id)
            return
        }
        if configuration.maximumConcurrentRequests != nil {
            scheduleAdmissionRequest(
                request, rawData: rawData, paramsMaterialized: paramsMaterialized,
                generation: generation)
            return
        }
        // Handle request in a separate task to avoid blocking the receive loop
        let isListen = request.method == OpenSubscriptionStream.name
        let handling = Task {
            _ = try? await self.handleRequest(
                request, rawData: rawData, paramsMaterialized: paramsMaterialized,
                sendResponse: true, generation: generation)
        }
        // Before the task runs; handleRequest removes it.
        if isListen { listenRequests[request.id] = handling }
    }

    // MARK: - Opt-in request admission

    private func checkedRequestEra(_ request: AnyRequest) throws -> RequestEra {
        let era = try StatelessRequests.classify(request.meta, served: configuration.protocolVersions)
        try StatelessRequests.checkProgressToken(request.meta)
        if case .handshake = era, handshakeVersions.isEmpty, request.method != Initialize.name {
            if request.meta?[MetaKey.protocolVersion] == nil {
                throw StatelessRequests.missingProtocolVersion(served: configuration.protocolVersions)
            }
            throw MCPError.unsupportedProtocolVersion(
                supported: configuration.protocolVersions, requested: request.meta?.protocolVersion)
        }
        return era
    }

    private var hasApplicationAdmissionSlot: Bool {
        configuration.maximumConcurrentRequests.map { applicationSlots.count < $0 } ?? true
    }

    private func scheduleAdmissionRequest(
        _ request: AnyRequest, rawData: Data? = nil, paramsMaterialized: Bool = true,
        generation: Int, batchToken: UInt64? = nil, batchIndex: Int? = nil
    ) {
        guard generation == connectionGeneration, activeConnection != nil else {
            if generation == connectionGeneration { startingRequests.removeValue(forKey: request.id) }
            return
        }
        nextAdmissionToken &+= 1
        var work = AdmissionWork(
            token: nextAdmissionToken, generation: generation, request: request,
            rawData: rawData, paramsMaterialized: paramsMaterialized,
            batchToken: batchToken, batchIndex: batchIndex)
        work.requiresApplicationSlot = batchToken.flatMap { admissionBatches[$0]?.containsApplicationRequests } ?? false
        admissionOwners[request.id] = work.token
        if let batchToken { admissionBatches[batchToken]?.owners[request.id] = work.token }
        if startingRequests[request.id] == true {
            startingRequests.removeValue(forKey: request.id)
            releaseAdmissionOwner(request.id, token: work.token)
            if let batchToken, let batchIndex,
                let batch = completeAdmissionBatchItem(batchToken, index: batchIndex, reply: nil)
            {
                enqueueCompletedAdmissionBatch(batch, generation: generation)
            }
            return
        }
        if work.usesPingCapacity {
            guard pingSlots.count < Self.maximumConcurrentPingRequests else {
                // Pool saturation must not turn an unavailable stateless ping into
                // a different wire error. Classification still precedes execution.
                let refusal: MCPError
                do {
                    let era = try checkedRequestEra(request)
                    if case .stateless(let info) = era {
                        refusal = .methodNotFound("ping is not available at protocol version \(info.protocolVersion)")
                    } else {
                        refusal = .internalError("Server overloaded")
                    }
                } catch {
                    refusal = MCPError.internalWireError(for: error)
                }
                refuseAdmissionWork(work, error: refusal)
                return
            }
            runAdmissionWork(work)
        } else if hasApplicationAdmissionSlot {
            runAdmissionWork(work)
        } else if admissionFIFO.count < configuration.maximumQueuedRequests {
            // Keep a compact raw frame until execution, or only the decoded value
            // when parameters were already materialized. Neither path creates a task.
            if paramsMaterialized, rawData != nil {
                let requiresApplicationSlot = work.requiresApplicationSlot
                work = AdmissionWork(
                    token: work.token, generation: generation, request: request,
                    rawData: nil, paramsMaterialized: true, batchToken: batchToken, batchIndex: batchIndex)
                work.requiresApplicationSlot = requiresApplicationSlot
            }
            admissionFIFO.append(work)
        } else {
            refuseAdmissionWork(work, error: .internalError("Server overloaded"))
        }
    }

    private func runAdmissionWork(_ work: AdmissionWork) {
        if work.usesPingCapacity { pingSlots.insert(work.token) }
        else { applicationSlots.insert(work.token) }
        admissionWork[work.token] = work
        let handling = Task { await self.executeAdmissionWork(work) }
        admissionTasks[work.token] = handling
        if let request = work.request, work.batchToken == nil, request.method == OpenSubscriptionStream.name {
            listenRequests[request.id] = handling
        }
    }

    /// Optional dispatch barrier for deterministic EOF tests.
    var admissionDispatchBarrier: (@Sendable () async -> Void)?
    private func executeAdmissionWork(_ work: AdmissionWork) async {
        if let admissionDispatchBarrier { await admissionDispatchBarrier() }
        defer { finishAdmissionWork(work) }
        guard work.generation == connectionGeneration, admissionWork[work.token] != nil else {
            if work.generation == connectionGeneration, let request = work.request {
                startingRequests.removeValue(forKey: request.id)
                if work.batchToken == nil, request.method == OpenSubscriptionStream.name,
                    !openedListenRequestIDs.contains(request.id)
                { listenRequests.removeValue(forKey: request.id) }
            }
            return
        }
        guard let request = work.request else {
            if let token = work.batchToken, let batch = admissionBatches.removeValue(forKey: token) {
                await deliverAdmissionBatch(batch, generation: work.generation)
            }
            return
        }
        var reply: BatchReply?
        do {
            if let response = try await handleRequest(
                request, rawData: work.rawData, paramsMaterialized: work.paramsMaterialized,
                sendResponse: work.batchToken == nil, generation: work.generation,
                admissionToken: work.batchToken == nil ? work.token : nil)
            {
                reply = .response(response)
            }
        } catch is CancellationError {
            reply = nil
        } catch {
            if work.batchToken != nil {
                reply = .response(AnyMethod.response(id: request.id, error: MCPError.internalWireError(for: error)))
            } else if !Task.isCancelled, work.generation == connectionGeneration {
                logger?.error("Error processing admitted request", metadata: [
                    "requestId": "\(LogRedaction.peerID(request.id))",
                    "method": "\(LogRedaction.peerText(request.method))",
                    "error": "\(LogRedaction.error(error))",
                ])
            }
        }
        guard work.generation == connectionGeneration, admissionWork[work.token] != nil else { return }
        if let token = work.batchToken, let index = work.batchIndex {
            if reply == nil { releaseAdmissionOwner(request.id, token: work.token) }
            if let batch = completeAdmissionBatchItem(token, index: index, reply: reply) {
                await deliverAdmissionBatch(batch, generation: work.generation)
            }
        }
    }

    private func completeAdmissionBatchItem(_ token: UInt64, index: Int, reply: BatchReply?) -> AdmissionBatch? {
        guard var batch = admissionBatches.removeValue(forKey: token) else { return nil }
        batch.replies[index] = reply
        batch.remaining -= 1
        if batch.remaining == 0 { return batch }
        admissionBatches[token] = batch
        return nil
    }

    private func deliverAdmissionBatch(_ batch: AdmissionBatch, generation: Int) async {
        defer { if generation == connectionGeneration { releaseAdmissionOwners(batch.owners) } }
        guard generation == connectionGeneration, !Task.isCancelled, let connection = activeConnection else { return }
        let replies = batch.replies.compactMap { $0 }
        guard !replies.isEmpty else { return }
        releaseAdmissionOwners(batch.owners)
        do { try await connection.send(encoder.encode(replies)) }
        catch {
            if !Task.isCancelled {
                logger?.error("Error delivering admitted batch", metadata: ["error": "\(LogRedaction.error(error))"])
            }
        }
    }

    private func refuseAdmissionWork(_ work: AdmissionWork, error: MCPError) {
        guard let request = work.request else { return }
        startingRequests.removeValue(forKey: request.id)
        let reply = BatchReply.response(AnyMethod.response(id: request.id, error: error))
        if let token = work.batchToken, let index = work.batchIndex {
            if let batch = completeAdmissionBatchItem(token, index: index, reply: reply) {
                enqueueCompletedAdmissionBatch(batch, generation: work.generation)
            }
        } else {
            transferAdmissionOwnersToRefusals([request.id: work.token])
            if !enqueueErrorReply(
                reply, generation: work.generation, requestID: request.id,
                admissionOwners: [request.id: work.token])
            {
                releaseRefusedAdmissionOwners([request.id: work.token], generation: work.generation)
            }
        }
    }

    private func enqueueCompletedAdmissionBatch(_ batch: AdmissionBatch, generation: Int) {
        let replies = batch.replies.compactMap { $0 }
        transferAdmissionOwnersToRefusals(batch.owners)
        if replies.isEmpty || !enqueueErrorReply(replies, generation: generation, admissionOwners: batch.owners) {
            releaseRefusedAdmissionOwners(batch.owners, generation: generation)
        }
    }

    private func transferAdmissionOwnersToRefusals(_ owners: [ID: UInt64]) {
        for (id, token) in owners where admissionOwners[id] == token {
            admissionOwners.removeValue(forKey: id)
            refusedRequestOwners[id] = token
        }
    }

    private func releaseRefusedAdmissionOwners(_ owners: [ID: UInt64], generation: Int) {
        guard generation == connectionGeneration else { return }
        for (id, token) in owners where refusedRequestOwners[id] == token {
            refusedRequestOwners.removeValue(forKey: id)
        }
    }

    private func releaseAdmissionOwner(_ id: ID, token: UInt64) {
        guard admissionOwners[id] == token else { return }
        admissionOwners.removeValue(forKey: id)
    }

    private func releaseAdmissionOwners(_ owners: [ID: UInt64]) {
        for (id, token) in owners { releaseAdmissionOwner(id, token: token) }
    }

    /// Completed dispatches, including stale-generation exits (for tests).
    private(set) var completedAdmissionDispatchCount = 0
    private func finishAdmissionWork(_ work: AdmissionWork) {
        completedAdmissionDispatchCount += 1
        guard work.generation == connectionGeneration, admissionWork.removeValue(forKey: work.token) != nil else { return }
        admissionTasks.removeValue(forKey: work.token)
        applicationSlots.remove(work.token)
        pingSlots.remove(work.token)
        if work.batchToken == nil, let request = work.request { releaseAdmissionOwner(request.id, token: work.token) }
        drainAdmissionFIFO()
    }

    private func drainAdmissionFIFO() {
        guard activeConnection != nil else { return }
        while hasApplicationAdmissionSlot, let work = admissionFIFO.popFirst() {
            guard work.generation == connectionGeneration else { continue }
            runAdmissionWork(work)
        }
    }

    private func releaseListenAdmissionSlot(_ id: ID) {
        guard let token = admissionOwners[id], applicationSlots.remove(token) != nil else { return }
        drainAdmissionFIFO()
    }

    private func resetRequestAdmission(keepingOpenListeners: Bool = false) {
        for (token, task) in admissionTasks {
            let isOpenListener = admissionWork[token]?.request.map { openedListenRequestIDs.contains($0.id) } ?? false
            if !keepingOpenListeners || !isOpenListener { task.cancel() }
        }
        while let queued = admissionFIFO.popFirst() {
            if let id = queued.request?.id { startingRequests.removeValue(forKey: id) }
        }
        admissionFIFO = AdmissionFIFO()
        admissionOwners = [:]
        admissionWork = [:]
        admissionTasks = [:]
        applicationSlots = []
        pingSlots = []
        admissionBatches = [:]
    }

    /// Fallback dispatch path for messages that did not match the clean `TopLevelJSONScanner` fast path.
    private func handleSlowPathMessage(_ data: Data, decoder: JSONDecoder, generation: Int) async throws {
        if (try? decoder.decode(JSONRPCMessageKind.self, from: data))?.isResponse == true,
            let response = try? decoder.decode(AnyResponse.self, from: data)
        {
            await handleResponse(response)
        } else if let request = try? decoder.decode(AnyRequest.self, from: data) {
            dispatchIncomingRequest(
                request, rawData: data, paramsMaterialized: true, generation: generation)
        } else if case .invalid(_, let id, let reason) = try? decoder.decode(
            JSONRPCMessageKind.self, from: data)
        {
            // JSON-RPC 2.0 §5: a request whose `id` or
            // `jsonrpc` is invalid gets -32600; it is not a
            // notification.
            if let id {
                enqueueErrorReply(
                    BatchReply.response(AnyMethod.response(id: id, error: .invalidRequest(reason))),
                    generation: generation,
                    requestID: id)
            } else {
                enqueueErrorReply(BatchReply.unattributedError(.invalidRequest(reason)), generation: generation)
            }
        } else if let message = try? decoder.decode(AnyMessage.self, from: data) {
            dispatchIncomingNotification(message, generation: generation)
        } else {
            // JSON-RPC 2.0 §5.1: -32700 for invalid JSON, -32600
            // for valid JSON that is not a message. Classified as
            // a batch item is: with its `id` when it is a string
            // or an integer, except for a response, whose `id`
            // names a request of this server, not one of the
            // peer, so it is answered with `"id": null` and fails
            // that request, which would otherwise never complete.
            guard let item = try? decoder.decode(Server.Batch.Item.self, from: data) else {
                let error = JSONRPCMessageKind.classificationError(for: data)
                logger?.warning("Invalid message", metadata: ["error": "\(LogRedaction.error(error))"])
                enqueueErrorReply(BatchReply.unattributedError(error), generation: generation)
                return
            }
            let error = MCPError.invalidRequest("Invalid JSON-RPC message")
            logger?.warning("Invalid message", metadata: ["error": "\(LogRedaction.error(error))"])
            switch item {
            case .invalid(let id?, _):
                enqueueErrorReply(
                    BatchReply.response(AnyMethod.response(id: id, error: error)),
                    generation: generation,
                    requestID: id)
            case .invalidResponse(let id, _):
                if let id { failPendingRequest(answeredBy: id) }
                enqueueErrorReply(BatchReply.unattributedError(error), generation: generation)
            case .invalid(nil, _), .request, .notification, .response:
                // A message read here was not read above.
                enqueueErrorReply(BatchReply.unattributedError(error), generation: generation)
            }
        }
    }

    /// Decodes a validated clean request without materializing `params` as a `Value` tree,
    /// except for `initialize` (which inspects `params` immediately during dispatch).
    internal static func decodeFastRequest(
        _ data: Data, id: ID, method: String, paramsMetaRange: Range<Int>?, decoder: JSONDecoder
    ) -> (request: Request<AnyMethod>, paramsMaterialized: Bool)? {
        if method == Initialize.name {
            guard let decoded = try? decoder.decode(AnyRequest.self, from: data) else { return nil }
            return (decoded, true)
        }
        let meta: Metadata?
        if let range = paramsMetaRange {
            let sliceStart = data.startIndex + range.lowerBound
            let sliceEnd = data.startIndex + range.upperBound
            // Account for the 2 enclosing containers (`root`, `params`) so sliced `_meta`
            // enforces the exact same nesting depth bound as full-message `Request` decoding.
            let slice = data[sliceStart..<sliceEnd]
            if case .object(let fields) = MCPJSON.parseValue(slice, enclosingDepth: 2) {
                meta = Metadata(fields: fields)
            } else if let decoded = try? Value.withDecodingDepthOffset(2, operation: {
                try decoder.decode(Metadata.self, from: slice)
            }) {
                meta = decoded
            } else {
                return nil
            }
        } else {
            meta = nil
        }
        return (Request<AnyMethod>(id: id, method: method, params: .null, meta: meta), false)
    }

    /// Sends a notification to connected clients without attaching it to a client request.
    ///
    /// List-changed and resource-updated notifications are published to open
    /// `subscriptions/listen` streams and, on an initialized handshake
    /// connection, sent on the connection. To send a notification on a
    /// request's stream from inside a handler, call ``HandlerContext/notify(_:)``.
    /// Every caller's matching stream receives them, including any custom `_meta`
    /// carried by the notification (client-request envelope keys are stripped and
    /// `io.modelcontextprotocol/subscriptionId` is stamped per stream); avoid
    /// attaching caller-private metadata here, or use ``notify(_:where:)`` to
    /// reach only some callers.
    ///
    /// - Parameter notification: The notification message to send.
    /// - Throws: ``MCPError/notConnected`` when the server is not started, or
    ///   the error of encoding or sending the notification.
    public func notify<N: Notification>(_ notification: Message<N>) async throws {
        try await notify(notification, matching: nil)
    }

    /// Sends a list-changed or resource-updated notification only to the
    /// `subscriptions/listen` streams whose caller `recipients` accepts, for
    /// example by the principal in `context.httpRequest`.
    ///
    /// On an `initialize` session the notification is also sent on the
    /// connection, as ``notify(_:)`` does: that session has one client.
    ///
    /// - Parameters:
    ///   - notification: The notification message to send.
    ///   - recipients: A predicate receiving each listener's ``HandlerContext`` and
    ///     returning `true` if that stream should receive the notification.
    /// - Throws: ``MCPError/notConnected`` when the server is not started, or
    ///   the error of encoding or sending the notification.
    public func notify<N: Notification>(
        _ notification: Message<N>, where recipients: @escaping @Sendable (HandlerContext) -> Bool
    ) async throws {
        try await notify(notification, matching: recipients)
    }

    private func notify<N: Notification>(
        _ notification: Message<N>, matching recipients: ((HandlerContext) -> Bool)?
    ) async throws {
        guard let connection = activeConnection else {
            throw MCPError.notConnected
        }

        let notificationData = try encoder.encode(notification)
        if let event = SubscriptionEvent(notification) {
            publish(event, to: recipients)
            guard isInitialized else { return }
        }
        try await connection.send(notificationData, options: TransportSendOptions(relatedRequestID: nil))
    }

    // MARK: - Context Operations

    private func beginContextSend(for lifetime: RequestLifetime, generation: Int) {
        let key = ContextSendKey(generation: generation, lifetime: ObjectIdentifier(lifetime))
        activeContextSends[key, default: 0] += 1
    }

    private func endContextSend(for lifetime: RequestLifetime, generation: Int) {
        let key = ContextSendKey(generation: generation, lifetime: ObjectIdentifier(lifetime))
        guard let current = activeContextSends[key] else { return }
        let remaining = current - 1
        if remaining <= 0 {
            activeContextSends.removeValue(forKey: key)
            if let waiters = contextSendWaiters.removeValue(forKey: key) {
                for waiter in waiters.values {
                    waiter.resolve(.success(()))
                }
            }
        } else {
            activeContextSends[key] = remaining
        }
    }

    private func drainContextSends(
        for lifetime: RequestLifetime,
        generation: Int,
        isListenStream: Bool,
        isCancelled: () -> Bool
    ) async {
        activeContextSendDrainCount += 1
        defer { activeContextSendDrainCount -= 1 }
        let key = ContextSendKey(generation: generation, lifetime: ObjectIdentifier(lifetime))
        while (activeContextSends[key] ?? 0) > 0,
            generation == connectionGeneration,
            connection != nil,
            isListenStream || (loopOutcome == nil && !isStopping && !isEndingLoop),
            !Task.isCancelled,
            !isCancelled()
        {
            let waiterID = nextContextSendWaiterID
            nextContextSendWaiterID &+= 1
            let slot = ResponseSlot<Void>()
            contextSendWaiters[key, default: [:]][waiterID] = slot
            defer {
                if let removed = contextSendWaiters[key]?.removeValue(forKey: waiterID) {
                    if contextSendWaiters[key]?.isEmpty == true {
                        contextSendWaiters.removeValue(forKey: key)
                    }
                    removed.resolve(.success(()))
                }
            }
            _ = try? await withTaskCancellationHandler {
                try await slot.value()
            } onCancel: {
                slot.resolve(.success(()))
            }
        }
    }

    private func clearContextSends(for lifetime: RequestLifetime, generation: Int) {
        let key = ContextSendKey(generation: generation, lifetime: ObjectIdentifier(lifetime))
        activeContextSends.removeValue(forKey: key)
        if let waiters = contextSendWaiters.removeValue(forKey: key) {
            for waiter in waiters.values {
                waiter.resolve(.success(()))
            }
        }
    }

    private func clearContextSends(for generation: Int, excluding preservedLifetimes: Set<ObjectIdentifier> = []) {
        let staleSendKeys = activeContextSends.keys.filter {
            $0.generation == generation && !preservedLifetimes.contains($0.lifetime)
        }
        for key in staleSendKeys {
            activeContextSends.removeValue(forKey: key)
        }
        let staleWaiterKeys = contextSendWaiters.keys.filter {
            $0.generation == generation && !preservedLifetimes.contains($0.lifetime)
        }
        for key in staleWaiterKeys {
            if let waiters = contextSendWaiters.removeValue(forKey: key) {
                for waiter in waiters.values {
                    waiter.resolve(.success(()))
                }
            }
        }
    }

    /// Begins a tracked context send on the current generation (for tests).
    func beginContextSendForTesting(lifetime: RequestLifetime) {
        beginContextSend(for: lifetime, generation: connectionGeneration)
    }

    /// Clears and immediately re-increments a lifetime's context sends in a single actor turn (for tests).
    func clearAndReIncrementContextSendForTesting(lifetime: RequestLifetime) {
        let generation = connectionGeneration
        clearContextSends(for: lifetime, generation: generation)
        beginContextSend(for: lifetime, generation: generation)
    }

    /// Runs `drainContextSends` on the current generation (for tests).
    func drainContextSendsForTesting(
        lifetime: RequestLifetime,
        isListenStream: Bool = false,
        isCancelled: @Sendable () -> Bool
    ) async {
        await drainContextSends(
            for: lifetime,
            generation: connectionGeneration,
            isListenStream: isListenStream,
            isCancelled: isCancelled)
    }

    func checkContextActive(_ context: HandlerContext) throws {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }
    }

    func notifyFromContext<N: Notification>(
        _ notification: Message<N>,
        context: HandlerContext
    ) async throws {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard let connection = activeConnection else {
            throw MCPError.notConnected
        }

        let generation = connectionGeneration
        let notificationData = try encoder.encode(notification)
        if let event = SubscriptionEvent(notification) {
            publish(event, to: nil)
            let sessionlessHandshake = isSessionless && !context.isStateless
            guard isInitialized || sessionlessHandshake else { return }
        }
        beginContextSend(for: context.lifetime, generation: generation)
        defer { endContextSend(for: context.lifetime, generation: generation) }
        try await connection.send(
            notificationData,
            options: TransportSendOptions(relatedRequestID: context.requestID)
        )
    }

    func sendTaskProgress(
        token: ProgressToken,
        progress: Double,
        total: Double?,
        message: String?,
        lifetime: RequestLifetime
    ) async throws {
        try lifetime.check()
        try Task.checkCancellation()
        guard let connection = activeConnection else {
            throw MCPError.notConnected
        }
        let notification = ProgressNotification.message(
            .init(progressToken: token, progress: progress, total: total, message: message)
        )
        let data = try encoder.encode(notification)
        try await connection.send(data, options: TransportSendOptions(relatedRequestID: nil))
    }

    func logFromContext(
        level: LogLevel,
        logger: String?,
        data: Value,
        context: HandlerContext
    ) async throws {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }
        if context.isStateless {
            guard let minimum = context.logLevel, level >= minimum else { return }
        } else if let minimum = clientLogLevel, level < minimum {
            return
        }
        let notification = LogMessageNotification.message(
            .init(level: level, logger: logger, data: data)
        )
        try await notifyFromContext(notification, context: context)
    }

    func requestInputFromContext(
        _ requests: [String: InputRequest],
        context: HandlerContext
    ) async throws -> [String: InputResponse] {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }
        if context.profile?.allowsServerRequests == false {
            let method = requests.sorted(by: { $0.key < $1.key }).first?.value.method ?? "input"
            throw MCPError.invalidRequest(
                "\(method) cannot be sent at protocol version \(context.protocolVersion ?? ""): return an input-required result"
            )
        }
        guard !requests.isEmpty else { return [:] }
        try Self.checkInputRequests(
            requests,
            method: context.method.isEmpty ? CallTool.name : context.method,
            declared: context.clientCapabilities,
            checkingCapabilities: context.clientCapabilities != nil || !isSessionless
        )
        return try await fulfill(requests, context: context)
    }

    func requestFormElicitationFromContext(
        message: String,
        requestedSchema: Elicitation.RequestedSchema,
        meta: Metadata?,
        context: HandlerContext
    ) async throws -> CreateElicitation.Result {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }
        if let refusal = serverRequestRefusal(CreateElicitation.name, context: context) {
            throw MCPError.invalidRequest(refusal)
        }
        try validateClientCapability("Form elicitation", context: context) { capabilities in
            guard let elicitation = capabilities.elicitation else { return false }
            return elicitation.form != nil || elicitation.url == nil
        }
        let request = CreateElicitation.request(
            .form(.init(message: message, requestedSchema: requestedSchema, meta: meta))
        )
        return try await sendAndAwait(
            request, context: context, cancellationReason: Self.stoppedWaitingReason)
    }

    func requestURLElicitationFromContext(
        message: String,
        url: URL,
        elicitationID: String,
        meta: Metadata?,
        context: HandlerContext
    ) async throws -> CreateElicitation.Result {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }
        if let refusal = serverRequestRefusal(CreateElicitation.name, context: context) {
            throw MCPError.invalidRequest(refusal)
        }
        try validateClientCapability("URL elicitation", context: context) {
            $0.elicitation?.url != nil
        }
        let request = CreateElicitation.request(
            .url(
                .init(
                    message: message,
                    url: url.absoluteString,
                    elicitationID: elicitationID,
                    meta: meta
                )
            )
        )
        return try await sendAndAwait(
            request, context: context, cancellationReason: Self.stoppedWaitingReason)
    }

    func requestSamplingFromContext(
        messages: [Sampling.Message],
        modelPreferences: Sampling.ModelPreferences?,
        systemPrompt: String?,
        includeContext: Sampling.ContextInclusion?,
        temperature: Double?,
        maxTokens: Int,
        stopSequences: [String]?,
        tools: [Tool]?,
        toolChoice: CreateSamplingMessage.ToolChoice?,
        meta: Metadata?,
        context: HandlerContext
    ) async throws -> CreateSamplingMessage.Result {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }
        if let refusal = serverRequestRefusal(CreateSamplingMessage.name, context: context) {
            throw MCPError.invalidRequest(refusal)
        }
        let params = CreateSamplingMessage.Parameters(
            messages: messages,
            maxTokens: maxTokens,
            modelPreferences: modelPreferences,
            systemPrompt: systemPrompt,
            includeContext: includeContext,
            temperature: temperature,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            meta: meta
        )
        try validateClientCapability(\.sampling, "Sampling", context: context)
        if params.usesTools {
            try validateClientCapability("Sampling with tools", evenIfNotStrict: true, context: context) {
                $0.sampling?.tools != nil
            }
        }
        if params.usesContext {
            try validateClientCapability("Sampling with context", context: context) {
                $0.sampling?.context != nil
            }
        }
        if let problem = params.toolMessageProblem() {
            throw MCPError.invalidParams(problem)
        }
        return try await sendAndAwait(
            CreateSamplingMessage.request(params),
            context: context,
            cancellationReason: Self.stoppedWaitingReason
        )
    }

    // MARK: - Subscriptions (2026-07-28)

    private enum SubscriptionPrincipal: Hashable {
        case anonymous
        case named(ExactString)

        init(_ principal: String?) {
            self = principal.map { .named(ExactString($0)) } ?? .anonymous
        }
    }

    private struct Listener {
        let filter: SubscriptionFilter
        /// `filter.resourceSubscriptions`, for lookups by the same code points.
        let resources: Set<ExactString>
        /// `filter.taskIDs`, for lookups by the same code points.
        let tasks: Set<ExactString>
        /// The caller, for ``notify(_:where:)``.
        let context: HandlerContext
        let events: AsyncStream<SubscriptionEvent>.Continuation
    }

    /// The longest resource URI a `subscriptions/listen` stream may name.
    static let maxSubscriptionURILength = 4096

    /// Narrows or refuses `subscriptions/listen` filters.
    private var subscriptionAuthorizer:
        (@Sendable (SubscriptionFilter, HandlerContext) async throws -> SubscriptionFilter)?

    /// Sets the check that narrows or refuses each `subscriptions/listen` stream.
    ///
    /// Runs for each `subscriptions/listen` stream (2026-07-28) with the requested filter and
    /// the caller's context, before the server acknowledges it. Return the filter to serve, for
    /// example without the resource URIs the caller may not read, or throw an `MCPError` to
    /// refuse the stream.
    ///
    /// Without one, any caller can listen to every list change and to any
    /// resource URI, and ``notify(_:)`` reaches every caller's matching
    /// stream.
    ///
    /// - Parameter authorize: An asynchronous closure receiving the requested
    ///   ``SubscriptionFilter`` and caller ``HandlerContext``, returning the
    ///   authorized filter or throwing an ``MCPError`` to refuse the stream.
    public func setSubscriptionAuthorizer(
        _ authorize: @escaping @Sendable (SubscriptionFilter, HandlerContext) async throws -> SubscriptionFilter
    ) {
        subscriptionAuthorizer = authorize
    }

    /// Identifies the caller of each `subscriptions/listen` stream.
    private var subscriptionPrincipal: PrincipalResolver?

    /// Sets how the server identifies the caller of a `subscriptions/listen`
    /// stream, so that ``Configuration/maximumSubscriptionStreamsPerPrincipal``
    /// limits each caller's open streams.
    ///
    /// Without it, only ``Configuration/maximumSubscriptionStreams`` applies,
    /// and one caller can hold every stream the server allows. Behind a
    /// shared transport, such as ``StatelessHTTPServerTransport``, that
    /// refuses every other caller's streams. Return the authenticated
    /// principal, such as the token subject; callers it returns `nil` for
    /// share one allowance. Set it before the server starts: streams opened
    /// earlier are not counted for a principal.
    ///
    /// - Parameter principal: Identifies the caller of a request, or `nil` to
    ///   count only the server-wide limit.
    public func setSubscriptionPrincipal(_ principal: PrincipalResolver?) {
        subscriptionPrincipal = principal
    }

    /// The most events buffered for a listen stream; older ones are dropped.
    /// Events are level triggers ("refetch"), so dropping duplicates is safe.
    static let listenerBufferSize = 256

    private func publish(_ event: SubscriptionEvent, to recipients: ((HandlerContext) -> Bool)?) {
        for listener in listeners.values
        where event.matches(listener.filter, resources: listener.resources, tasks: listener.tasks) {
            if let recipients, !recipients(listener.context) { continue }
            listener.events.yield(event)
        }
    }

    /// The number of open `subscriptions/listen` streams.
    var openSubscriptionCount: Int { listeners.count }

    /// The number of `subscriptions/listen` requests still being handled.
    var listenRequestCount: Int { listenRequests.count }

    /// The task handling `subscriptions/listen` for `id`, if tracked. Tests await it.
    func listenRequestTask(for id: ID) -> Task<Void, Never>? { listenRequests[id] }

    /// Overrides the timeout ``stop()`` waits for open listen streams to drain (for tests).
    func setListenDrainTimeout(_ duration: Duration) {
        listenDrainTimeout = duration
    }

    /// Overrides the timeout graceful EOF waits for queued error replies to flush (for tests).
    func setErrorReplyDrainTimeout(_ duration: Duration) {
        errorReplyDrainTimeout = duration
    }

    /// Overrides the byte budget for queued and in-flight out-of-band error replies (for tests).
    func setErrorReplyQueueByteCapacity(_ bytes: Int) {
        errorReplyQueueByteCapacity = max(1, bytes)
    }

    /// Ends every open `subscriptions/listen` stream with its result.
    public func closeSubscriptions() {
        for listener in listeners.values {
            listener.events.finish()
        }
    }

    /// The part of a filter this server honors: kinds whose capability it declares.
    private func honored(_ requested: SubscriptionFilter) -> SubscriptionFilter {
        SubscriptionFilter(
            toolsListChanged: requested.toolsListChanged && capabilities.tools?.listChanged == true,
            promptsListChanged: requested.promptsListChanged && capabilities.prompts?.listChanged == true,
            resourcesListChanged: requested.resourcesListChanged && capabilities.resources?.listChanged == true,
            resourceSubscriptions: capabilities.resources?.subscribe == true
                && requested.resourceSubscriptions?.isEmpty == false
                ? requested.resourceSubscriptions : nil,
            taskIDs: requested.taskIDs?.isEmpty == false ? requested.taskIDs : nil)
    }

    /// The requested filter with duplicate URIs removed; throws -32602 for
    /// too many or too long URIs.
    private func checked(_ requested: SubscriptionFilter) throws -> SubscriptionFilter {
        var filter = requested
        if let uris = requested.resourceSubscriptions {
            var seen: Set<ExactString> = []
            let unique = uris.filter { seen.insert(ExactString($0)).inserted }
            guard unique.count <= configuration.maximumSubscriptionsPerStream else {
                throw MCPError.invalidParams(
                    "A listen stream may name at most \(configuration.maximumSubscriptionsPerStream) resources")
            }
            guard unique.allSatisfy({ $0.utf8.count <= Self.maxSubscriptionURILength }) else {
                throw MCPError.invalidParams(
                    "Resource URIs may have at most \(Self.maxSubscriptionURILength) bytes")
            }
            filter.resourceSubscriptions = unique
        }
        if let ids = requested.taskIDs {
            var seen: Set<ExactString> = []
            let unique = ids.filter { seen.insert(ExactString($0)).inserted }
            guard unique.count <= configuration.maximumSubscriptionsPerStream else {
                throw MCPError.invalidParams(
                    "A listen stream may name at most \(configuration.maximumSubscriptionsPerStream) tasks")
            }
            guard unique.allSatisfy({ $0.utf8.count <= Self.maxSubscriptionURILength }) else {
                throw MCPError.invalidParams("Task ids may have at most \(Self.maxSubscriptionURILength) bytes")
            }
            filter.taskIDs = unique
        }
        return filter
    }

    /// Serves one `subscriptions/listen` stream: acknowledges, then forwards
    /// matching events until the client goes away or the server closes it.
    private func serveListen(
        _ params: OpenSubscriptionStream.Parameters, context: HandlerContext
    ) async throws -> OpenSubscriptionStream.Result {
        guard let connection else {
            throw MCPError.notConnected
        }
        guard let active = activeConnection, active === connection else {
            throw MCPError.connectionClosed
        }
        let generation = connectionGeneration
        let principalResolver = subscriptionPrincipal
        var principal: SubscriptionPrincipal?
        func checkActive() throws {
            try Task.checkCancellation()
            guard !isStopping, generation == connectionGeneration,
                let current = self.activeConnection, current === connection
            else {
                throw MCPError.connectionClosed
            }
        }
        func checkCapacity() throws {
            try checkActive()
            guard listeners.count + inFlightListenCount < configuration.maximumSubscriptionStreams else {
                throw MCPError.invalidRequest("Too many open \(OpenSubscriptionStream.name) streams")
            }
            guard let principal else { return }
            let open = listenerCountsByPrincipal[principal, default: 0]
            guard open < configuration.maximumSubscriptionStreamsPerPrincipal else {
                throw MCPError.invalidRequest("Too many open \(OpenSubscriptionStream.name) streams for this caller")
            }
        }
        var requested = try checked(params.notifications)
        if requested.taskIDs?.isEmpty == false {
            guard context.clientCapabilities?.declaresTasksExtension == true else {
                throw MCPError.missingRequiredClientCapabilities(
                    .init(extensions: [ExtensionID.tasks: [:]]),
                    message: "Task notifications need the \(ExtensionID.tasks) extension")
            }
        }
        try checkCapacity()
        if let principalResolver {
            guard configuration.maximumSubscriptionStreamsPerPrincipal > 0 else {
                throw MCPError.invalidRequest("Too many open \(OpenSubscriptionStream.name) streams for this caller")
            }
            principal = SubscriptionPrincipal(await principalResolver.principal(for: context))
            try checkCapacity()
        }
        // Reserve global and per-principal slots before awaiting authorization,
        // task lookups, or task observer registration so bursts cannot fan out
        // past the configured limits while admission is suspended.
        var hasInFlightReservation = true
        inFlightListenCount += 1
        if let principal {
            listenerCountsByPrincipal[principal, default: 0] += 1
        }
        defer {
            if generation == connectionGeneration {
                if hasInFlightReservation { inFlightListenCount -= 1 }
                if let principal {
                    let remaining = (listenerCountsByPrincipal[principal] ?? 1) - 1
                    listenerCountsByPrincipal[principal] = remaining > 0 ? remaining : nil
                }
            }
        }
        if let authorize = subscriptionAuthorizer {
            requested = try checked(try await authorize(requested, context))
            try checkActive()
        }
        if let ids = requested.taskIDs, !ids.isEmpty {
            requested.taskIDs = try await visibleTasks(ids, context: context)
            try checkActive()
            if requested.taskIDs != nil, let manager = taskManager {
                await observeTasks(manager)
                try checkActive()
            }
        }
        let filter = honored(requested)
        var meta = Metadata()
        meta.subscriptionID = context.requestID

        let (events, continuation) = AsyncStream<SubscriptionEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.listenerBufferSize))
        let token = nextListenerToken
        nextListenerToken += 1
        // Register before the acknowledgement so no event is lost; the
        // acknowledgement is still first because only this task writes.
        hasInFlightReservation = false
        inFlightListenCount -= 1
        listeners[token] = Listener(
            filter: filter, resources: Set((filter.resourceSubscriptions ?? []).map { ExactString($0) }),
            tasks: Set((filter.taskIDs ?? []).map { ExactString($0) }),
            context: context, events: continuation)
        if listenRequests[context.requestID] != nil {
            openedListenRequestIDs.insert(context.requestID)
        }
        releaseListenAdmissionSlot(context.requestID)
        defer { listeners[token] = nil }

        let ack = Message<SubscriptionsAcknowledgedNotification>(
            .init(notifications: filter), meta: meta)
        try await connection.send(
            encoder.encode(ack), options: TransportSendOptions(relatedRequestID: context.requestID))

        for await event in events {
            try await connection.send(
                encoder.encode(event.message(subscriptionID: context.requestID)),
                options: TransportSendOptions(relatedRequestID: context.requestID))
        }
        try Task.checkCancellation()
        return OpenSubscriptionStream.Result(meta: meta)
    }

    /// After the result that closes a `subscriptions/listen` stream the
    /// server ended, sends `notifications/cancelled` for it: a server MUST
    /// send one when it tears a subscription down. Over HTTP the end of the
    /// response is the teardown, so nothing is sent there; nor after a
    /// stream the client cancelled.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation
    private func sendListenTeardown(_ id: ID) async {
        guard !isSessionless, let connection else { return }
        let cancelled = CancelledNotification.message(.init(requestID: id, reason: "Subscription closed"))
        do {
            try await connection.send(encoder.encode(cancelled))
        } catch {
            logger?.debug("Listen teardown not sent", metadata: ["error": "\(LogRedaction.error(error))"])
        }
    }

    /// Send a request to the client and return a Task for the response
    func send<M: Method>(_ request: Request<M>, context: HandlerContext? = nil) throws -> Task<M.Result, Error> {
        try context?.lifetime.check()
        guard let connection = activeConnection else {
            throw MCPError.notConnected
        }

        if let refusal = serverRequestRefusal(M.name, context: context) {
            throw MCPError.invalidRequest(refusal)
        }

        let requestData = try encoder.encode(request)
        let relatedRequestID = context?.requestID
        let lifetime = context?.lifetime
        let generation = connectionGeneration
        let warning = unassociatedRequestWarning(M.name, relatedTo: relatedRequestID)

        outgoingRequestPhases[request.id] = .unsent
        inFlightSendCount += 1
        let requestTask = Task<M.Result, Error> {
            try await withCheckedThrowingContinuation { continuation in
                Task {
                    defer { self.inFlightSendCount -= 1 }
                    if let hook = self.beforeRegisteringOutgoingRequest {
                        await hook()
                    }
                    if let warning {
                        self.logger?.warning("\(warning)", metadata: ["method": "\(M.name)"])
                    }
                    // No suspension from here to the registration, so a
                    // withdraw either finds the id unsent or registered.
                    guard generation == self.connectionGeneration,
                        !self.isStopping,
                        !self.isEndingLoop,
                        self.loopOutcome == nil
                    else {
                        // `stop()` or stream end closed the connection before the request was
                        // registered, and no longer resumes it.
                        let closeError: MCPError
                        if generation != self.connectionGeneration {
                            closeError = .connectionClosed
                        } else if let ending = self.endingLoop, ending.run == self.loopRun {
                            closeError = ending.failure
                        } else if case .failure(let error) = self.loopOutcome {
                            closeError = Self.loopFailureError(for: error)
                        } else {
                            closeError = .connectionClosed
                        }
                        continuation.resume(throwing: closeError)
                        return
                    }
                    guard case .unsent = self.outgoingRequestPhases.removeValue(forKey: request.id) else {
                        // Withdrawn before it was registered.
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if let context {
                        do {
                            try context.lifetime.check()
                        } catch {
                            continuation.resume(throwing: error)
                            return
                        }
                    }
                    // Add pending response before sending
                    self.addPendingResponse(
                        id: request.id,
                        continuation: continuation,
                        type: M.Result.self,
                        relatedRequestID: relatedRequestID
                    )
                    self.outgoingRequestPhases[request.id] = .sending

                    // Send the request
                    let sendError: (any Swift.Error)?
                    if let lifetime {
                        self.beginContextSend(for: lifetime, generation: generation)
                    }
                    do {
                        defer {
                            if let lifetime {
                                self.endContextSend(for: lifetime, generation: generation)
                            }
                        }
                        try await connection.send(
                            requestData, options: TransportSendOptions(relatedRequestID: relatedRequestID))
                        sendError = nil
                    } catch {
                        sendError = error
                    }

                    guard generation == self.connectionGeneration else { return }
                    let phase = self.outgoingRequestPhases.removeValue(forKey: request.id)
                    if case .withdrawnWhileSending(
                        let pending, let withdrawalRelatedID, let withdrawalLifetime, let reason
                    ) = phase {
                        defer { pending.resume(throwing: CancellationError()) }
                        if sendError == nil {
                            await self.sendWithdrawal(
                                id: request.id,
                                relatedTo: withdrawalRelatedID,
                                lifetime: withdrawalLifetime ?? lifetime,
                                reason: reason,
                                on: connection,
                                generation: generation)
                        }
                    } else if let sendError {
                        // If send fails, remove pending response and resume with error
                        if let pending = self.removePendingResponse(id: request.id)?.pending {
                            pending.resume(throwing: sendError)
                        }
                    }
                }
            }
        }

        return requestTask
    }

    /// Why a request to the client cannot be sent now, or `nil` when it can.
    ///
    /// In a handler, the request's revision decides. Outside one, for example
    /// in a background or detached task or in a task body, the connection
    /// decides: a negotiated handshake revision allows the request; a
    /// connection that served a stateless request, or a server that serves no
    /// handshake revision, is at 2026-07-28, which has no server-to-client
    /// requests (SEP-2260); and a sessionless transport has no stream outside a
    /// request, so the request would wait for an answer that never comes.
    private func serverRequestRefusal(_ method: String, context: HandlerContext? = nil) -> String? {
        if let context {
            guard context.profile?.allowsServerRequests == false else { return nil }
            return
                "\(method) cannot be sent at protocol version \(context.protocolVersion ?? ""): return an input-required result"
        }
        if let protocolVersion {
            guard !Version.profile(for: protocolVersion).allowsServerRequests else { return nil }
            return "\(method) cannot be sent at protocol version \(protocolVersion)"
        }
        if servedStatelessRequest || handshakeVersions.isEmpty {
            let version =
                configuration.protocolVersions.first { !Version.profile(for: $0).allowsServerRequests }
                ?? Version.stateless[0]
            return "\(method) cannot be sent at protocol version \(version)"
        }
        if isSessionless {
            return "\(method) cannot be sent outside a client request: the transport has no stream for it"
        }
        return nil
    }

    /// The warning to log when `method` is sent while the server handles no
    /// client request, the first time only; otherwise `nil`.
    ///
    /// SEP-2260 requires `sampling/createMessage` and `elicitation/create` to
    /// belong to a client request. 2025-11-25 and earlier do not require it, so
    /// the request is sent anyway. `ping` and `roots/list` are not checked: at
    /// 2025-11-25 a server can ask for roots after
    /// `notifications/roots/list_changed`.
    private func unassociatedRequestWarning(_ method: String, relatedTo relatedRequestID: ID?) -> String? {
        guard method == CreateSamplingMessage.name || method == CreateElicitation.name else { return nil }
        if let id = relatedRequestID, pendingRequestTasks[id] != nil { return nil }
        guard unassociatedRequestMethods.insert(method).inserted else { return nil }
        return "\(method) was sent while the server handled no client request. SEP-2260 requires "
            + "this request to belong to a client request: send it from the handler of the request "
            + "that needs it. At 2026-07-28, return an input request instead. This warning is "
            + "logged once for each method."
    }

    /// Whether the application registered handling for `method`, either via
    /// `setHandler(for:_:)` or via a high-level `addTool`/`addPrompt`/
    /// `addResource`/`addResourceTemplate`/`addCompletion` registration.
    private func hasRegisteredHandling(for method: String) -> Bool {
        let key = ExactString(method)
        if methodHandlers[key] != nil, !defaultHandlerMethods.contains(key) {
            return true
        }
        switch method {
        case ListTools.name, CallTool.name:
            return !toolRegistry.isEmpty
        case ListPrompts.name, GetPrompt.name:
            return !promptRegistry.isEmpty
        case ListResources.name, ListResourceTemplates.name, ReadResource.name:
            return resourceRegistry.hasResources || resourceRegistry.hasTemplates
        case Complete.name:
            return !completionRegistry.isEmpty
        default:
            return false
        }
    }

    /// The warning for a stateless request refused because its capability is
    /// not declared, when the application registered handling for `method`,
    /// once per method; else `nil`.
    private func undeclaredCapabilityWarning(_ method: String) -> String? {
        guard hasRegisteredHandling(for: method),
            undeclaredCapabilityMethods.insert(method).inserted
        else { return nil }
        return "\(method) has a handler, but the server does not declare the capability it belongs to, so "
            + "stateless requests for it are refused with -32601. Omit capabilities: to derive capabilities "
            + "automatically, or declare the capability explicitly. This warning is logged once for each method."
    }

    private func addPendingResponse<T: Sendable & Decodable>(
        id: ID,
        continuation: CheckedContinuation<T, Swift.Error>,
        type: T.Type,
        relatedRequestID: ID? = nil
    ) {
        pendingRequests[id] = (
            pending: AnyPendingRequest(PendingRequest(continuation: continuation)),
            relatedRequestID: relatedRequestID
        )
    }

    private func removePendingResponse(id: ID) -> (pending: AnyPendingRequest, relatedRequestID: ID?)? {
        return pendingRequests.removeValue(forKey: id)
    }

    /// Fails the request `id` names, answered by a message that cannot be
    /// read; it would otherwise never complete.
    private func failPendingRequest(answeredBy id: ID) {
        removePendingResponse(id: id)?.pending.resume(
            throwing: MCPError.internalError("The client sent an invalid response"))
    }

    // MARK: - Sampling

    /// Requests sampling from the connected client.
    ///
    /// Sampling allows servers to request LLM completions through the client,
    /// enabling sophisticated agentic behaviors while maintaining human-in-the-loop control.
    ///
    /// The sampling flow follows these steps:
    /// 1. Server sends a `sampling/createMessage` request to the client
    /// 2. Client reviews the request and can modify it
    /// 3. Client samples from an LLM
    /// 4. Client reviews the completion
    /// 5. Client returns the result to the server
    ///
    /// Sends `sampling/createMessage` without attaching it to a client request,
    /// logging one SEP-2260 warning for the method. From a request handler, call
    /// ``HandlerContext/requestSampling(messages:modelPreferences:systemPrompt:includeContext:temperature:maxTokens:stopSequences:tools:toolChoice:meta:)``
    /// instead so the request belongs to that client request.
    ///
    /// With `tools`, the model can ask for tool calls: the result then has
    /// ``Sampling/StopReason/toolUse`` and one tool use block for each call.
    /// To continue, send a new request with the history, the assistant
    /// message with the tool uses, and a user message with one tool result
    /// for each tool use. Limit the number of rounds, and send
    /// `toolChoice: .disabled` on the last round to get a final
    /// answer.
    ///
    /// Cancelling the task that awaits this method withdraws the request: the
    /// client gets `notifications/cancelled`, and this throws
    /// `CancellationError`. The notification takes the route of the request.
    /// Over HTTP, after the client cancelled the request whose handler awaits
    /// this method, that route is closed: ``StatefulHTTPServerTransport`` sends
    /// it on the session's GET stream, or stores it for replay when none is
    /// open, and ``StatelessHTTPServerTransport`` doesn't send it. When the
    /// client has already answered, this returns the answer and sends no
    /// `notifications/cancelled`.
    ///
    /// - Parameters:
    ///   - messages: The conversation history to send to the LLM
    ///   - modelPreferences: Model selection preferences
    ///   - systemPrompt: Optional system prompt
    ///   - includeContext: What MCP context to include
    ///   - temperature: Controls randomness (0.0 to 1.0)
    ///   - maxTokens: Maximum tokens to generate
    ///   - stopSequences: Array of sequences that stop generation
    ///   - tools: Tools the model can use during this request. They do not
    ///     need to be tools of the server.
    ///   - toolChoice: Whether the model can, must, or must not use the tools.
    ///   - meta: Optional request metadata
    /// - Returns: The sampling result containing the model used, stop reason, role, and content
    /// - Throws: ``MCPError/notConnected`` when the server is not started;
    ///   ``MCPError/connectionClosed`` when the server stops while an uncancelled
    ///   caller is waiting; ``MCPError/methodNotFound(_:)`` when the request has `tools`
    ///   or `toolChoice` and the client did not declare `sampling.tools`. In
    ///   strict mode, also when the client did not declare `sampling`, or when
    ///   `includeContext` is not `none` and the client did not declare
    ///   `sampling.context`. ``MCPError/invalidParams(_:)`` when the messages
    ///   break the rules for tool uses and tool results. The SDK checks these
    ///   before it sends the request. `CancellationError` when the task that
    ///   awaits this method is cancelled before the client answers (including
    ///   when ``stop()`` cancels a running handler).
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling
    @available(*, deprecated, message: "Sampling is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, call the API of an LLM provider from the server.")
    public func requestSampling(
        messages: [Sampling.Message],
        modelPreferences: Sampling.ModelPreferences? = nil,
        systemPrompt: String? = nil,
        includeContext: Sampling.ContextInclusion? = nil,
        temperature: Double? = nil,
        maxTokens: Int,
        stopSequences: [String]? = nil,
        tools: [Tool]? = nil,
        toolChoice: CreateSamplingMessage.ToolChoice? = nil,
        meta: Metadata? = nil
    ) async throws -> CreateSamplingMessage.Result {
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }

        let params = CreateSamplingMessage.Parameters(
            messages: messages,
            maxTokens: maxTokens,
            modelPreferences: modelPreferences,
            systemPrompt: systemPrompt,
            includeContext: includeContext,
            temperature: temperature,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            meta: meta
        )
        try validateClientCapability(\.sampling, "Sampling")
        // The specification forbids tools without `sampling.tools` (a MUST),
        // so this check does not depend on strict mode.
        if params.usesTools {
            try validateClientCapability("Sampling with tools", evenIfNotStrict: true) {
                $0.sampling?.tools != nil
            }
        }
        if params.usesContext {
            try validateClientCapability("Sampling with context") { $0.sampling?.context != nil }
        }
        if let problem = params.toolMessageProblem() {
            throw MCPError.invalidParams(problem)
        }

        return try await sendAndAwait(
            CreateSamplingMessage.request(params), cancellationReason: Self.stoppedWaitingReason)
    }

    // MARK: - Elicitation

    /// Requests user input from the client using form-based elicitation.
    ///
    /// Sends `elicitation/create` without attaching it to a client request, logging
    /// one SEP-2260 warning for the method. From a request handler, call
    /// ``HandlerContext/requestElicitation(message:requestedSchema:meta:)`` instead
    /// so the request belongs to that client request.
    ///
    /// Cancelling the task that awaits this method withdraws the request: the
    /// client gets `notifications/cancelled`, and this throws
    /// `CancellationError`. When the client has already answered, this returns
    /// the answer and sends no `notifications/cancelled`.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user.
    ///   - requestedSchema: JSON schema describing the expected response.
    ///   - meta: Optional request metadata.
    /// - Returns: The elicitation result containing the action and optional content.
    /// - Throws: ``MCPError/notConnected`` when the server is not started;
    ///   ``MCPError/connectionClosed`` when the server stops while an uncancelled
    ///   caller is waiting; ``MCPError`` if the request fails; `CancellationError`
    ///   when the task that awaits this method is cancelled before the client
    ///   answers (including when ``stop()`` cancels a running handler).
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
    public func requestElicitation(
        message: String,
        requestedSchema: Elicitation.RequestedSchema = .init(),
        meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }

        try validateClientCapability("Form elicitation") { capabilities in
            guard let elicitation = capabilities.elicitation else { return false }
            return elicitation.form != nil || elicitation.url == nil
        }

        let request = CreateElicitation.request(
            .form(
                .init(
                    message: message,
                    requestedSchema: requestedSchema,
                    meta: meta
                )
            )
        )

        return try await sendAndAwait(request, cancellationReason: Self.stoppedWaitingReason)
    }

    /// Replaced by ``requestElicitation(message:requestedSchema:meta:)``.
    @available(
        *, unavailable,
        message: "Drop mode:; requestElicitation(message:requestedSchema:meta:) sends a form elicitation"
    )
    public func requestElicitation(
        message: String,
        requestedSchema: Elicitation.RequestedSchema,
        mode: Elicitation.Mode?,
        _meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        fatalError()
    }

    /// Requests user input from the client using URL-based elicitation.
    ///
    /// Sends `elicitation/create` without attaching it to a client request, logging
    /// one SEP-2260 warning for the method. From a request handler, call
    /// ``HandlerContext/requestElicitation(message:url:elicitationID:meta:)``
    /// instead so the request belongs to that client request.
    ///
    /// Cancelling the task that awaits this method withdraws the request: the
    /// client gets `notifications/cancelled`, and this throws
    /// `CancellationError`. When the client has already answered, this returns
    /// the answer and sends no `notifications/cancelled`.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user.
    ///   - url: The URL to direct the user to.
    ///   - elicitationID: Unique identifier for this elicitation.
    ///   - meta: Optional request metadata.
    /// - Returns: The elicitation result containing the action and optional content.
    /// - Throws: ``MCPError/notConnected`` when the server is not started;
    ///   ``MCPError/connectionClosed`` when the server stops while an uncancelled
    ///   caller is waiting; ``MCPError`` if the request fails; `CancellationError`
    ///   when the task that awaits this method is cancelled before the client
    ///   answers (including when ``stop()`` cancels a running handler).
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
    public func requestElicitation(
        message: String,
        url: URL,
        elicitationID: String,
        meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }

        try validateClientCapability("URL elicitation") { $0.elicitation?.url != nil }

        let request = CreateElicitation.request(
            .url(
                .init(
                    message: message,
                    url: url.absoluteString,
                    elicitationID: elicitationID,
                    meta: meta
                )
            )
        )

        return try await sendAndAwait(request, cancellationReason: Self.stoppedWaitingReason)
    }

    /// Replaced by ``requestElicitation(message:url:elicitationID:meta:)``.
    @available(
        *, unavailable,
        message: "Pass a URL: requestElicitation(message:url:elicitationID:meta:)"
    )
    public func requestElicitation(
        message: String,
        url: String,
        elicitationId: String,
        _meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        fatalError()
    }

    // MARK: - Logging

    /// Sends a log message notification to connected clients without attaching it to a request.
    ///
    /// On handshake connections the built-in `logging/setLevel` handler records the client's
    /// level, and messages below it are not sent; before the client sets a level, every message
    /// is sent. From inside a request handler, call ``HandlerContext/log(level:logger:data:)-(_,_,Value)``
    /// instead so stateless (2026-07-28) requests receive logs gated by their `_meta` level on
    /// the request's stream.
    ///
    /// - Parameters:
    ///   - level: The severity level of the log message
    ///   - logger: Optional logger name to identify the source
    ///   - data: Arbitrary JSON-serializable data for the log message
    /// - Throws: ``MCPError/notConnected`` if the server is not started, or a
    ///   transport error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging
    @available(*, deprecated, message: "Logging is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, log to stderr (stdio) or use OpenTelemetry.")
    public func log(
        level: LogLevel,
        logger: String? = nil,
        data: Value
    ) async throws {
        if let minimum = clientLogLevel, level < minimum {
            return
        }
        let notification = LogMessageNotification.message(
            .init(level: level, logger: logger, data: data)
        )
        try await notify(notification)
    }

    /// Sends a log message notification with codable data.
    ///
    /// Convenience method that encodes data to JSON before sending.
    ///
    /// - Parameters:
    ///   - level: The severity level of the log message
    ///   - logger: Optional logger name to identify the source
    ///   - data: Any codable data for the log message
    /// - Throws: ``MCPError/notConnected`` if the server is not started, or an
    ///   encoding or transport error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging
    @available(*, deprecated, message: "Logging is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, log to stderr (stdio) or use OpenTelemetry.")
    public func log<T: Codable>(
        level: LogLevel,
        logger: String? = nil,
        data: T
    ) async throws {
        let value = try Value(encoding: data)
        try await log(level: level, logger: logger, data: value)
    }

    // MARK: - Roots

    /// Requests the list of roots from the connected client.
    ///
    /// Roots define filesystem boundaries that servers can operate within.
    /// The client must have declared the `roots` capability and registered
    /// a roots handler for this to work.
    ///
    /// Cancelling the task that awaits this method withdraws the request: the
    /// client gets `notifications/cancelled`, and this throws
    /// `CancellationError`. The notification takes the route of the request.
    /// Over HTTP, after the client cancelled the request whose handler awaits
    /// this method, that route is closed: ``StatefulHTTPServerTransport`` sends
    /// it on the session's GET stream, or stores it for replay when none is
    /// open, and ``StatelessHTTPServerTransport`` doesn't send it. When the
    /// client has already answered, this returns the answer and sends no
    /// `notifications/cancelled`.
    ///
    /// - Returns: Array of Root objects representing accessible directories/files
    /// - Throws: ``MCPError/notConnected`` when the server is not started;
    ///   ``MCPError/connectionClosed`` when the server stops while an uncancelled
    ///   caller is waiting; ``MCPError`` if the client doesn't support roots or
    ///   request fails; `CancellationError` when the task that awaits this method
    ///   is cancelled before the client answers (including when ``stop()`` cancels
    ///   a running handler).
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
    @available(*, deprecated, message: "Roots is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, pass directories or files in tool arguments, resource URIs or server configuration.")
    public func listRoots() async throws -> [Root] {
        guard activeConnection != nil else {
            throw MCPError.notConnected
        }

        try validateClientCapability(\.roots, "Roots")

        let request = ListRoots.request()
        let result = try await sendAndAwait(request, cancellationReason: Self.stoppedWaitingReason)
        return result.roots
    }

    /// A JSON-RPC batch of requests, notifications and responses
    struct Batch: Sendable {
        /// An item in a JSON-RPC batch
        enum Item: Sendable {
            case request(Request<AnyMethod>)
            case notification(Message<AnyNotification>)
            /// An answer to a request this server sent; it gets no reply.
            case response(Response<AnyMethod>)
            /// An answer to a request this server sent that cannot be read:
            /// it fails the request its `id` names, and is answered with
            /// -32600 and `"id": null`.
            case invalidResponse(answering: ID?, reason: String)
            case invalid(id: ID?, reason: String)
        }

        var items: [Item]

        init(items: [Item]) {
            self.items = items
        }
    }

    /// A JSON-RPC response or an error whose `id` is `null` (JSON-RPC 2.0 §5, §6).
    enum BatchReply: ErrorReplyPayload, Sendable {
        case response(Response<AnyMethod>)
        case unattributedError(MCPError)

        /// Shortest possible JSON encoding of any `BatchReply` (`{"jsonrpc":"2.0","id":0,"result":0}`).
        static let minimumPossibleEncodedBytes = 35

        func encode(to encoder: Encoder) throws {
            switch self {
            case .response(let response):
                try response.encode(to: encoder)
            case .unattributedError(let error):
                var container = encoder.container(keyedBy: Keys.self)
                try container.encode("2.0", forKey: .jsonrpc)
                try container.encodeNil(forKey: .id)
                try container.encode(error, forKey: .error)
            }
        }

        /// Non-allocating strict UTF-8 byte lower bound for this reply's JSON encoding.
        ///
        /// Never overestimates the actual encoded byte length so no reply that fits within
        /// the byte budget can be rejected before encoding.
        var minimumEncodedByteCount: Int {
            switch self {
            case .unattributedError(let error):
                // `{"jsonrpc":"2.0","id":null,"error":` (35) + error + `}` (1)
                return Self.saturatingAdd(36, Self.minimumEncodedErrorBytes(error))
            case .response(let response):
                // `{"jsonrpc":"2.0","id":` (22) + id + `,` (1) + member + `}` (1)
                let base = Self.saturatingAdd(24, Self.minimumEncodedIDBytes(response.id))
                switch response.result {
                case .success:
                    // `"result":` (9) + at least 1 byte JSON value
                    return Self.saturatingAdd(base, 10)
                case .failure(let error):
                    // `"error":` (8) + error
                    return Self.saturatingAdd(base, Self.saturatingAdd(8, Self.minimumEncodedErrorBytes(error)))
                }
            }
        }

        func minimumEncodedBytes(exceeding limit: Int) -> Bool {
            minimumEncodedByteCount > limit
        }

        private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? Int.max : sum
        }

        private static func decimalByteCount(_ value: Int) -> Int {
            var remaining = value / 10
            var count = value < 0 ? 2 : 1
            while remaining != 0 {
                count += 1
                remaining /= 10
            }
            return count
        }

        private static func minimumEncodedIDBytes(_ id: ID?) -> Int {
            guard let id else { return 4 } // null
            switch id {
            case .string(let value):
                return saturatingAdd(2, value.utf8.count)
            case .number(let value):
                return decimalByteCount(value)
            }
        }

        private static func minimumEncodedErrorBytes(_ error: MCPError) -> Int {
            // `{"code":` + code + `,"message":"` + wireMessage + `"}` = 22 + code + message (+ optional `,"data":...`)
            var bytes = saturatingAdd(22, decimalByteCount(error.code.rawValue))
            switch error {
            case .parseError(let detail):
                bytes = saturatingAdd(bytes, 25) // "Parse error: Invalid JSON"
                if let detail {
                    // `": "` in message (2 + detail) + `,"data":{"detail":"..."}` (21 + detail)
                    bytes = saturatingAdd(bytes, saturatingAdd(23, saturatingAdd(detail.utf8.count, detail.utf8.count)))
                }
            case .invalidRequest(let detail):
                bytes = saturatingAdd(bytes, 15) // "Invalid Request"
                if let detail {
                    bytes = saturatingAdd(bytes, saturatingAdd(23, saturatingAdd(detail.utf8.count, detail.utf8.count)))
                }
            case .methodNotFound(let detail):
                bytes = saturatingAdd(bytes, 16) // "Method not found"
                if let detail {
                    bytes = saturatingAdd(bytes, saturatingAdd(23, saturatingAdd(detail.utf8.count, detail.utf8.count)))
                }
            case .invalidParams(let detail):
                bytes = saturatingAdd(bytes, 14) // "Invalid params"
                if let detail {
                    bytes = saturatingAdd(bytes, saturatingAdd(23, saturatingAdd(detail.utf8.count, detail.utf8.count)))
                }
            case .internalError(let detail):
                bytes = saturatingAdd(bytes, 14) // "Internal error"
                if let detail {
                    bytes = saturatingAdd(bytes, saturatingAdd(23, saturatingAdd(detail.utf8.count, detail.utf8.count)))
                }
            case .headerMismatch(let detail):
                bytes = saturatingAdd(bytes, 15) // "Header mismatch"
                if let detail {
                    bytes = saturatingAdd(bytes, saturatingAdd(23, saturatingAdd(detail.utf8.count, detail.utf8.count)))
                }
            case .serverError(_, let message, let data):
                bytes = saturatingAdd(bytes, message.utf8.count)
                if data != nil {
                    bytes = saturatingAdd(bytes, 9) // `,"data":` (8) + >= 1 byte JSON value
                }
            case .resourceNotFound(let uri, let message):
                bytes = saturatingAdd(bytes, message?.utf8.count ?? saturatingAdd(20, uri.utf8.count))
                bytes = saturatingAdd(bytes, saturatingAdd(18, uri.utf8.count)) // `,"data":{"uri":"..."}`
            case .missingRequiredClientCapabilities(_, let message):
                bytes = saturatingAdd(bytes, message?.utf8.count ?? 36)
                bytes = saturatingAdd(bytes, 35) // `,"data":{"requiredCapabilities":{}}`
            case .unsupportedProtocolVersion:
                bytes = saturatingAdd(bytes, 24) // `,"data":{"supported":[]}`
            case .urlElicitationRequired(let message, _):
                bytes = saturatingAdd(bytes, message.utf8.count)
                bytes = saturatingAdd(bytes, 27) // `,"data":{"elicitations":[]}`
            case .connectionClosed, .transportError, .notConnected, .alreadyConnected, .requestFinished:
                break
            }
            return bytes
        }

        private enum Keys: String, CodingKey { case jsonrpc, id, error }
    }

    /// Dispatches a JSON-RPC batch received on the receive loop.
    ///
    /// Empty and invalid-only batches have no request handlers to execute, so their
    /// notifications are dispatched immediately in FIFO order and their error replies
    /// are routed synchronously through the bounded error-reply queue (preserving
    /// graceful-EOF delivery and bounding invalid-batch floods). Batches containing
    /// requests run in a tracked task off the receive loop with bounded concurrency.
    private func dispatchIncomingBatch(_ batch: Batch, generation: Int) {
        logger?.trace("Processing batch request", metadata: ["size": "\(batch.items.count)"])
        guard generation == connectionGeneration, loopOutcome == nil, !isStopping, !isEndingLoop else {
            if generation == connectionGeneration {
                for case .request(let request) in batch.items {
                    startingRequests.removeValue(forKey: request.id)
                }
            }
            return
        }

        if batch.items.isEmpty {
            // Empty batch is invalid according to JSON-RPC spec
            enqueueErrorReply(
                BatchReply.unattributedError(MCPError.invalidRequest("Batch array must not be empty")),
                generation: generation)
            return
        }

        // Preserve deterministic batch order for replies and FIFO arrival order
        // for notifications, while executing independent requests concurrently.
        var repliesByIndex = Array<BatchReply?>(repeating: nil, count: batch.items.count)
        var pendingRequests: [(Int, Request<AnyMethod>)] = []

        for (index, item) in batch.items.enumerated() {
            switch item {
            case .request(let request):
                pendingRequests.append((index, request))

            case .notification(let notification):
                // Handle notification in batch order (no response needed)
                dispatchIncomingNotification(notification, generation: generation)

            case .response:
                // Handled by the receive loop.
                continue

            case .invalidResponse(_, let reason):
                // The request it answers was failed by the receive loop.
                repliesByIndex[index] = .unattributedError(.invalidRequest(reason))

            case .invalid(let id, let reason):
                let error = MCPError.invalidRequest(reason)
                if let id {
                    repliesByIndex[index] = .response(AnyMethod.response(id: id, error: error))
                } else {
                    repliesByIndex[index] = .unattributedError(error)
                }
            }
        }

        if pendingRequests.isEmpty {
            let replies = repliesByIndex.compactMap { $0 }
            if !replies.isEmpty {
                enqueueErrorReply(replies, generation: generation)
            }
            return
        }

        if configuration.maximumConcurrentRequests != nil {
            nextBatchToken &+= 1
            let token = nextBatchToken
            admissionBatches[token] = AdmissionBatch(
                replies: repliesByIndex, remaining: pendingRequests.count,
                containsApplicationRequests: pendingRequests.contains { $0.1.method != Ping.name })
            for (index, request) in pendingRequests {
                scheduleAdmissionRequest(request, generation: generation, batchToken: token, batchIndex: index)
            }
            return
        }
        nextBatchToken &+= 1
        let token = nextBatchToken
        let initialReplies = repliesByIndex
        let requests = pendingRequests
        let batchTask = Task { [weak self] in
            guard let self else { return }
            await self.runBatch(
                token: token,
                initialReplies: initialReplies,
                pendingRequests: requests,
                generation: generation)
        }
        activeBatchTasks[token] = batchTask
    }

    private func runBatch(
        token: UInt64,
        initialReplies: [BatchReply?],
        pendingRequests: [(Int, Request<AnyMethod>)],
        generation: Int
    ) async {
        defer {
            if generation == connectionGeneration {
                activeBatchTasks.removeValue(forKey: token)
            }
        }
        do {
            try await handleBatch(
                initialReplies: initialReplies,
                pendingRequests: pendingRequests,
                generation: generation)
        } catch {
            if !Task.isCancelled {
                logger?.error("Error processing batch", metadata: ["error": "\(LogRedaction.error(error))"])
            }
        }
    }

    private func executeBatchedRequest(
        _ request: Request<AnyMethod>,
        at index: Int,
        generation: Int
    ) async -> (Int, BatchReply?) {
        do {
            // For batched requests, collect responses instead of sending immediately
            if let response = try await handleRequest(
                request, sendResponse: false, generation: generation)
            {
                return (index, .response(response))
            }
            return (index, nil)
        } catch is CancellationError {
            return (index, nil)
        } catch {
            let mcpError = MCPError.internalWireError(for: error)
            return (index, .response(AnyMethod.response(id: request.id, error: mcpError)))
        }
    }

    /// Process a batch's admitted requests with bounded concurrency and send the collected replies.
    ///
    /// - Parameter generation: The ``connectionGeneration`` the batch was
    ///   received in; nothing is sent once ``stop()`` or EOF ended it.
    private func handleBatch(
        initialReplies: [BatchReply?],
        pendingRequests: [(Int, Request<AnyMethod>)],
        generation: Int
    ) async throws {
        var nextIndex = 0
        defer {
            if generation == connectionGeneration {
                while nextIndex < pendingRequests.count {
                    startingRequests.removeValue(forKey: pendingRequests[nextIndex].1.id)
                    nextIndex += 1
                }
            }
        }
        guard generation == connectionGeneration, loopOutcome == nil, !isStopping, !isEndingLoop, !Task.isCancelled else {
            return
        }

        var repliesByIndex = initialReplies

        await withTaskGroup(of: (Int, BatchReply?).self) { group in
            let initialLimit = min(pendingRequests.count, Self.maxBatchConcurrency)
            while nextIndex < initialLimit,
                !Task.isCancelled,
                generation == connectionGeneration,
                loopOutcome == nil,
                !isStopping,
                !isEndingLoop
            {
                let (index, request) = pendingRequests[nextIndex]
                nextIndex += 1
                group.addTask {
                    await self.executeBatchedRequest(request, at: index, generation: generation)
                }
            }
            for await (index, reply) in group {
                repliesByIndex[index] = reply
                if nextIndex < pendingRequests.count,
                    !Task.isCancelled,
                    generation == connectionGeneration,
                    loopOutcome == nil,
                    !isStopping,
                    !isEndingLoop
                {
                    let (nextItemIndex, nextRequest) = pendingRequests[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await self.executeBatchedRequest(
                            nextRequest, at: nextItemIndex, generation: generation)
                    }
                }
            }
        }

        let replies = repliesByIndex.compactMap { $0 }

        // Send collected responses if any
        if !replies.isEmpty,
            !Task.isCancelled,
            generation == connectionGeneration,
            loopOutcome == nil,
            !isStopping,
            !isEndingLoop
        {
            let responseData = try encoder.encode(replies)

            guard let connection = activeConnection else {
                throw MCPError.notConnected
            }

            try await connection.send(responseData)
        }
    }

    // MARK: - Request and Message Handling

    /// Handle a request and either send the response immediately or return it
    ///
    /// - Parameters:
    ///   - request: The request to handle
    ///   - sendResponse: Whether to send the response immediately (true) or return it (false)
    ///   - generation: The ``connectionGeneration`` the request was received
    ///     in. Once ``stop()`` changed it, the request is not answered and
    ///     `nil` is returned.
    /// - Returns: The response when sendResponse is false
    private func handleRequest(
        _ request: Request<AnyMethod>,
        rawData: Data? = nil,
        paramsMaterialized: Bool = true,
        sendResponse: Bool = true,
        generation: Int,
        admissionToken: UInt64? = nil
    ) async throws -> Response<AnyMethod>? {
        // While the request is tracked, a request that reuses its id is
        // refused (`admit(_:)`): in `startingRequests` until its handler task
        // is registered, so that a cancellation arriving first is kept, then
        // in `pendingRequestTasks`, and, for a listen stream the receive loop
        // started, in `listenRequests`. Tracking stops before the response is
        // sent: a client that has the response may reuse the id. After
        // `stop()` the entries of `startingRequests`, `pendingRequestTasks`,
        // and `listenRequests` are gone, or belong to the next connection.
        let isListenStream = sendResponse && request.method == OpenSubscriptionStream.name
        // Each return before the handler task is registered calls this once.
        func untrackStarting() {
            if generation == connectionGeneration {
                if let admissionToken { releaseAdmissionOwner(request.id, token: admissionToken) }
                if isListenStream {
                    listenRequests.removeValue(forKey: request.id)
                    openedListenRequestIDs.remove(request.id)
                }
                startingRequests.removeValue(forKey: request.id)
            }
        }

        // Received on a connection that `stop()` or loop-end already closed or began tearing down.
        guard generation == connectionGeneration,
            isListenStream ? connection != nil : activeConnection != nil
        else {
            untrackStarting()
            return nil
        }

        logger?.trace(
            "Processing request",
            metadata: [
                "method": "\(LogRedaction.peerText(request.method))",
                "id": "\(LogRedaction.peerID(request.id))",
            ])

        // Replies with an error without running a handler; not once `stop()`
        // ended the connection or the request was cancelled.
        func reject(_ error: MCPError) async throws -> Response<AnyMethod>? {
            let wasCancelled = generation == connectionGeneration && startingRequests[request.id] == true
            untrackStarting()
            guard generation == connectionGeneration else { return nil }
            guard isListenStream ? connection != nil : activeConnection != nil else { return nil }
            if wasCancelled || Task.isCancelled { return nil }
            let response = AnyMethod.response(id: request.id, error: error)
            if sendResponse {
                try await self.sendResponse(response)
                return nil
            }
            return response
        }

        let era: RequestEra
        do {
            era = try checkedRequestEra(request)
        } catch let error as MCPError {
            return try await reject(error)
        } catch {
            untrackStarting()
            throw error
        }

        switch era {
        case .handshake:
            // checkedRequestEra rejects non-initialize requests when no handshake revision is served.
            if StatelessRequests.statelessOnlyMethods.contains(request.method) {
                return try await reject(
                    .methodNotFound("\(request.method) requires protocol version 2026-07-28 or later"))
            }
            // A server that lists no handshake revision serves no handshake request.
            if handshakeVersions.isEmpty {
                let requested = request.params.objectValue?["protocolVersion"]?.stringValue
                return try await reject(
                    .unsupportedProtocolVersion(
                        supported: configuration.protocolVersions, requested: requested))
            }
            // The client SHOULD NOT send requests other than pings before the
            // server has responded to the initialize request. Without a
            // session there is nothing to initialize.
            if configuration.isStrict, !isInitialized, !isSessionless,
                request.method != Initialize.name, request.method != Ping.name
            {
                return try await reject(.invalidRequest("Server is not initialized"))
            }
        case .stateless(let info):
            if StatelessRequests.removedMethods.contains(request.method) {
                return try await reject(
                    .methodNotFound(
                        "\(request.method) is not available at protocol version \(info.protocolVersion)"))
            }
            if !sendResponse && request.method == OpenSubscriptionStream.name {
                return try await reject(
                    .invalidRequest("\(OpenSubscriptionStream.name) cannot be sent in a batch"))
            }
            if !StatelessRequests.isDeclared(request.method, in: capabilities) {
                if generation == connectionGeneration, let warning = undeclaredCapabilityWarning(request.method) {
                    logger?.warning("\(warning)", metadata: ["method": "\(LogRedaction.peerText(request.method))"])
                }
                return try await reject(
                    .methodNotFound("\(request.method): capability not declared by the server"))
            }
            // Before the task is looked up: no existence leak to undeclared clients.
            if TaskMethods.v2.contains(request.method), taskManager != nil,
                !info.clientCapabilities.declaresTasksExtension
            {
                return try await reject(
                    .missingRequiredClientCapabilities(
                        .init(extensions: [ExtensionID.tasks: [:]]),
                        message: "\(request.method) needs the \(ExtensionID.tasks) extension"))
            }
        }

        // Find handler for method name
        guard let handler = methodHandlers[ExactString(request.method)] else {
            return try await reject(.methodNotFound("Unknown method: \(request.method)"))
        }

        // Ask the transport for the originating HTTP request so handlers can observe
        // headers/auth via `context.httpRequest`. Transports that don't carry HTTP
        // context (stdio, in-memory) return nil.
        let httpRequest = await connection?.httpRequest(for: request.id)
        // `stop()` or loop-end may have started meanwhile, or a new connection may have started.
        guard generation == connectionGeneration,
            isListenStream ? connection != nil : activeConnection != nil
        else {
            untrackStarting()
            return nil
        }
        let lifetime = RequestLifetime()
        let initializeParams: Initialize.Parameters? =
            if case .handshake = era, request.method == Initialize.name {
                try? decoder.decode(Initialize.Parameters.self, from: encoder.encode(request.params))
            } else {
                nil
            }
        var dispatchContext: HandlerContext
        switch era {
        case .handshake where isSessionless:
            // No session: each request stands alone, and only its
            // `MCP-Protocol-Version` header says which revision it uses.
            let header = httpRequest?.value(forHeader: HTTPHeaderName.protocolVersion)
            dispatchContext = HandlerContext(
                server: self,
                lifetime: lifetime,
                requestID: request.id,
                method: request.method,
                meta: request.meta,
                httpRequest: httpRequest,
                protocolVersion: header.flatMap { Version.handshake.contains($0) ? $0 : nil },
                clientCapabilities: initializeParams?.capabilities,
                clientInfo: initializeParams?.clientInfo,
                logLevel: nil,
                isStateless: false)
        case .handshake:
            dispatchContext = HandlerContext(
                server: self,
                lifetime: lifetime,
                requestID: request.id,
                method: request.method,
                meta: request.meta,
                httpRequest: httpRequest,
                protocolVersion: protocolVersion,
                clientCapabilities: initializeParams?.capabilities ?? clientCapabilities,
                clientInfo: initializeParams?.clientInfo ?? clientInfo,
                logLevel: nil,
                isStateless: false)
        case .stateless(let info):
            dispatchContext = HandlerContext(
                server: self,
                lifetime: lifetime,
                requestID: request.id,
                method: request.method,
                meta: request.meta,
                httpRequest: httpRequest,
                protocolVersion: info.protocolVersion,
                clientCapabilities: info.clientCapabilities,
                clientInfo: info.clientInfo,
                logLevel: info.logLevel,
                isStateless: true)
        }
        if !dispatchContext.isStateless {
            let bridgeContext = dispatchContext
            dispatchContext.inputBridge = { [weak self] requests in
                guard let self else { throw MCPError.notConnected }
                return try await self.fulfill(requests, context: bridgeContext)
            }
        }
        let taskManager = request.method == CallTool.name ? taskManager : nil
        let resourceSources =
            request.method == ReadResource.name || request.method == ListResources.name ? builtInResourceSources : []
        let applicationList =
            (!defaultHandlerMethods.contains(ExactString(ListResources.name)) || resourceRegistry.hasResources)
            ? methodHandlers[ExactString(ListResources.name)] : nil
        let handlerContext = dispatchContext
        // Checked in the handler task, after the admission check, so it can be
        // cancelled and an unauthorized client cannot trigger it.
        let headerCheck: HTTPRequest? =
            handlerContext.isStateless && request.method == CallTool.name
                && handlerContext.profile?.usesStandardHeaders == true
            ? httpRequest : nil
        let cacheHint = configuration.cacheHints[request.method] ?? configuration.defaultCacheHint
        let serverInfoValue = encodedServerInfoValue
        let annotate: @Sendable (Response<AnyMethod>) -> Response<AnyMethod> = {
            [info, serverInfoValue] response in
            guard handlerContext.isStateless, case .success(let value) = response.result else {
                return response
            }
            return Response(
                id: response.id,
                result: Swift.Result.success(
                    StatelessRequests.annotate(
                        value, method: request.method, serverInfo: info,
                        serverInfoValue: serverInfoValue, cacheHint: cacheHint)))
        }

        let statelessAnnotation: StatelessResponseAnnotation? =
            handlerContext.isStateless
            ? StatelessResponseAnnotation(
                serverInfo: info,
                serverInfoValue: serverInfoValue,
                serverInfoMeta: encodedServerInfoMeta,
                method: request.method,
                cacheHint: cacheHint,
                isCacheable: StatelessRequests.cacheableMethods.contains(request.method))
            : nil

        // The admission check runs for `initialize`, for every 2026-07-28 request,
        // behind a sessionless transport for every handshake request, and for any
        // handshake request received before a session is initialized.
        let gatesRequest =
            handlerContext.isStateless || request.method == Initialize.name || isSessionless || !isInitialized
        let check = gatesRequest ? admissionCheck : nil
        if handlerContext.isStateless, check == nil {
            servedStatelessRequest = true
        }

        let mayUseBuiltInResources =
            !resourceSources.isEmpty
            && (request.method == ReadResource.name || request.method == ListResources.name)
        let typedListHandler =
            (sendResponse && request.method == ListTools.name) ? typedListToolsHandler : nil
        let usesRegistryList = typedListHandler != nil && usesRegistryForListTools
        let canEncodeDirectly =
            sendResponse
            && !mayUseBuiltInResources
            && request.method != Initialize.name
            && request.method != ListTools.name

        // Create a task to handle the request with cancellation support.
        let handlerTask = Task<EncodedHandlerResponse, Error> {
            do {
                // Check if task was cancelled before starting
                try Task.checkCancellation()

                if let check {
                    do {
                        try await check(handlerContext)
                    } catch let error as MCPError {
                        return .any(AnyMethod.response(id: request.id, error: error))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return .any(
                            AnyMethod.response(
                                id: request.id,
                                error: .invalidRequest("Request refused: \(error.localizedDescription)")))
                    }
                    try Task.checkCancellation()
                    guard generation == self.connectionGeneration else {
                        throw CancellationError()
                    }
                    if handlerContext.isStateless {
                        self.markServedStatelessRequest(generation: generation)
                    }
                }

                // Lazily decode `AnyRequest` from `rawData` only when a check or built-in handler
                // needs `request.params` as a `Value` tree. Fail closed if decoding fails so
                // header and task validation gates can never see a placeholder `.null` params.
                var materializedRequest: Request<AnyMethod>? = paramsMaterialized ? request : nil
                func resolveRequest() throws -> Request<AnyMethod> {
                    if let materializedRequest { return materializedRequest }
                    guard let rawData else {
                        throw MCPError.invalidRequest("Invalid JSON-RPC message")
                    }
                    do {
                        let decoded = try self.decoder.decode(AnyRequest.self, from: rawData)
                        materializedRequest = decoded
                        return decoded
                    } catch {
                        throw MCPError.invalidRequest("Invalid JSON-RPC message")
                    }
                }

                var listing: ToolListing?
                if let http = headerCheck,
                    let mismatch = try await self.parameterHeaderError(
                        resolveRequest: resolveRequest, http: http, context: handlerContext, listing: &listing)
                {
                    return .any(AnyMethod.response(id: request.id, error: mismatch))
                }

                if let declared = handlerContext.clientCapabilities {
                    DeprecationNotices.current.log(forClient: declared, to: self.logger)
                }

                var context = handlerContext
                if let manager = taskManager {
                    let resolvedForTask = try resolveRequest()
                    do {
                        context.taskRuntime = try await self.taskRuntime(
                            for: resolvedForTask, context: handlerContext, manager: manager,
                            connectionGeneration: generation, listing: &listing)
                    } catch let error as MCPError {
                        return .any(annotate(AnyMethod.response(id: request.id, error: error)))
                    }
                }

                // Fast path: decode `Request<M>` directly from raw JSON and encode `Response<M>`
                // directly to JSON bytes without intermediate `Value` materialization.
                if let typedListHandler {
                    return try await self.handleListToolsDirectly(
                        id: request.id,
                        rawData: rawData,
                        request: request,
                        typedHandler: typedListHandler,
                        usesRegistry: usesRegistryList,
                        context: context,
                        statelessAnnotation: statelessAnnotation)
                }
                if canEncodeDirectly {
                    return try await handler.callEncoding(
                        rawData: rawData,
                        request: rawData == nil ? request : nil,
                        context: context,
                        annotation: statelessAnnotation)
                }

                // Handle request and get response
                let resolved = try resolveRequest()
                var response: Response<AnyMethod>
                if !resourceSources.isEmpty,
                    let served = try await Self.builtInResources(
                        resolved, context: context, sources: resourceSources,
                        applicationList: applicationList, cacheHint: cacheHint)
                {
                    response = served
                } else {
                    response = try await handler(resolved, context: context)
                }
                if request.method == Initialize.name, !handlerContext.isStateless,
                    case .success(let value) = response.result,
                    let params = initializeParams,
                    !self.isInitialized
                {
                    let negotiated =
                        value.objectValue?["protocolVersion"]?.stringValue ?? params.protocolVersion
                    let negotiatedCaps: Capabilities? = value.objectValue?["capabilities"].flatMap { capValue in
                        guard let data = try? self.encoder.encode(capValue) else { return nil }
                        return try? self.decoder.decode(Capabilities.self, from: data)
                    }
                    self.completeCustomInitialize(
                        params: params,
                        protocolVersion: negotiated,
                        capabilities: negotiatedCaps,
                        generation: generation,
                        context: context
                    )
                }
                if request.method == ListTools.name {
                    response = self.postProcessListToolsResponse(
                        response, policy: ListToolsPostProcessing(context: handlerContext))
                }
                return .any(annotate(response))
            } catch is CancellationError {
                // Request was cancelled, don't send a response per MCP spec
                logger?.debug(
                    "Request cancelled",
                    metadata: [
                        "id": "\(LogRedaction.peerID(request.id))",
                        "method": "\(LogRedaction.peerText(request.method))",
                    ]
                )
                throw CancellationError()
            } catch {
                let mcpError = MCPError.internalWireError(for: error)
                return .any(AnyMethod.response(id: request.id, error: mcpError))
            }
        }

        // Store the handler task and lifetime for potential cancellation
        pendingRequestTasks[request.id] = handlerTask
        pendingRequestLifetimes[request.id] = lifetime
        if startingRequests.removeValue(forKey: request.id) == true {
            // `notifications/cancelled` arrived before the task was registered.
            lifetime.cancel()
            handlerTask.cancel()
        }

        // Stops tracking the request, once, before its response is sent or
        // when it returns. After `notifications/cancelled` the task's entry
        // may belong to a request that reused the id.
        var isTracked = true
        func release() {
            guard isTracked else { return }
            isTracked = false
            if generation == connectionGeneration {
                if let admissionToken { releaseAdmissionOwner(request.id, token: admissionToken) }
                if isListenStream {
                    listenRequests.removeValue(forKey: request.id)
                    openedListenRequestIDs.remove(request.id)
                }
                if pendingRequestTasks[request.id] == handlerTask {
                    pendingRequestTasks.removeValue(forKey: request.id)
                    pendingRequestLifetimes.removeValue(forKey: request.id)
                }
            }
        }
        defer {
            lifetime.finish()
            release()
        }

        do {
            let outcome = try await handlerTask.value
            lifetime.finish()
            // Cancelled after it created a task: no one will learn the task's id.
            if handlerTask.isCancelled, let manager = taskManager {
                let decodedResponse: Response<AnyMethod>? = switch outcome {
                case .any(let r): r
                case .encoded(let data): try? decoder.decode(AnyResponse.self, from: data)
                }
                if let decodedResponse,
                    case .success(let value) = decodedResponse.result,
                    let taskID = value.objectValue?["taskId"]?.stringValue
                        ?? value.objectValue?["task"]?.objectValue?["taskId"]?.stringValue
                {
                    if generation == connectionGeneration {
                        notifiedTasks[taskID] = nil
                    }
                    _ = try? await manager.cancel(id: taskID)
                    return nil
                }
            }
            // `stop()` ended the connection while the handler ran.
            guard generation == connectionGeneration else { return nil }
            // The handler returned although it was cancelled: the receiver of
            // `notifications/cancelled` SHOULD NOT send a response for the
            // cancelled request (2025-11-25 basic/utilities/cancellation).
            if handlerTask.isCancelled { return nil }
            // Non-listen requests suppress their reply once shutdown or loop-end begins,
            // while open `subscriptions/listen` streams still flush their closing result.
            guard isListenStream ? connection != nil : activeConnection != nil else { return nil }

            await drainContextSends(
                for: lifetime,
                generation: generation,
                isListenStream: isListenStream,
                isCancelled: { handlerTask.isCancelled })
            guard generation == connectionGeneration else { return nil }
            if handlerTask.isCancelled { return nil }
            guard isListenStream ? connection != nil : activeConnection != nil else { return nil }

            if sendResponse {
                // The teardown of a stream the server closed names the id: it
                // stays in flight until then, and a cancellation that arrives
                // meanwhile still skips the teardown.
                let isSuccess: Bool = switch outcome {
                case .encoded: true
                case .any(let response):
                    if case .success = response.result { true } else { false }
                }
                let tearsDown = request.method == OpenSubscriptionStream.name && isSuccess
                if !tearsDown { release() }
                switch outcome {
                case .encoded(let data):
                    try await self.sendEncodedResponse(data)
                case .any(let response):
                    try await self.sendResponse(response)
                }
                if tearsDown, !handlerTask.isCancelled {
                    await sendListenTeardown(request.id)
                }
                return nil
            }

            switch outcome {
            case .any(let response):
                return response
            case .encoded(let data):
                return try decoder.decode(AnyResponse.self, from: data)
            }
        } catch is CancellationError {
            lifetime.finish()
            // Request was cancelled, don't send a response per MCP spec
            return nil
        } catch {
            lifetime.finish()
            guard generation == connectionGeneration else { return nil }
            if handlerTask.isCancelled { return nil }
            guard isListenStream ? connection != nil : activeConnection != nil else { return nil }
            // This should not happen as errors are caught in the task
            let mcpError = MCPError.internalWireError(for: error)
            let response = AnyMethod.response(id: request.id, error: mcpError)

            await drainContextSends(
                for: lifetime,
                generation: generation,
                isListenStream: isListenStream,
                isCancelled: { handlerTask.isCancelled })
            guard generation == connectionGeneration else { return nil }
            if handlerTask.isCancelled { return nil }
            guard isListenStream ? connection != nil : activeConnection != nil else { return nil }

            if sendResponse {
                release()
                try await self.sendResponse(response)
                return nil
            }

            return response
        }
    }

    // MARK: - Custom headers (SEP-2243)

    /// Returns `true` when `string` starts with `prefix` under ASCII case-insensitive comparison.
    private static func hasASCIIPrefix(_ string: String, _ prefix: String) -> Bool {
        let s = string.utf8
        let p = prefix.utf8
        guard s.count >= p.count else { return false }
        var si = s.startIndex
        var pi = p.startIndex
        while pi < p.endIndex {
            var a = s[si]
            var b = p[pi]
            if a != b {
                if a >= 0x41 && a <= 0x5A { a &+= 32 }
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if a != b { return false }
            }
            s.formIndex(after: &si)
            p.formIndex(after: &pi)
        }
        return true
    }

    /// Whether `tools/list` is currently served by the SDK's `toolRegistry` (not an application handler).
    private var usesRegistryForListTools: Bool {
        !hasApplicationHandler(for: ListTools.self) && methodHandlers[ExactString(ListTools.name)] != nil
    }

    /// Checks the `Mcp-Param-*` headers of a `tools/call` against its
    /// arguments, using the input schemas of the `tools/list` handler.
    ///
    /// Fails closed: a call that carries `Mcp-Param-*` headers is refused
    /// with -32020 when the tool's schema cannot be found, and a call with
    /// arguments or headers to a tool hidden for an invalid annotation is
    /// refused. A call with neither has nothing to check and is let through.
    private func parameterHeaderError(
        resolveRequest: () throws -> Request<AnyMethod>,
        http: HTTPRequest,
        context: HandlerContext,
        listing: inout ToolListing?
    ) async throws -> MCPError? {
        let hasHeaders = http.headers.keys.contains { Self.hasASCIIPrefix($0, MCPRequestHeaders.parameterPrefix) }
        guard methodHandlers[ExactString(ListTools.name)] != nil else {
            return hasHeaders ? .headerMismatch("No input schema to check the Mcp-Param headers against") : nil
        }
        // O(1) fast path for high-level `addTool` servers without any header annotations —
        // skips decoding `request.params` as `Value` altogether.
        if usesRegistryForListTools && !hasHeaders && !toolRegistry.hasAnyHeaderAnnotations {
            return nil
        }
        let request = try resolveRequest()
        let params = request.params.objectValue
        let arguments = params?["arguments"]
        // Nothing to compare: skip the schema lookup.
        if arguments?.objectValue?.isEmpty ?? true, !hasHeaders { return nil }
        let name = params?["name"]?.stringValue ?? ""

        switch try await toolInfo(named: name, context: context, request: request, listing: &listing)?.headers {
        case .valid(let parameters)?:
            // Single-valued, and a value may contain commas: only separate
            // field lines count as a repeat.
            if let repeated = parameters.first(where: {
                http.isRepeated($0.headerName, valuesMayContainCommas: true)
            }) {
                return .headerMismatch("\(repeated.headerName) header appears more than once")
            }
            return MCPRequestHeaders.validate(parameters, arguments: arguments, header: http.value(forHeader:))
                .map { MCPError.headerMismatch($0) }
        case .invalid?:
            return .headerMismatch("The tool has an invalid \(MCPRequestHeaders.schemaKeyword) annotation")
        case nil:
            return hasHeaders ? .headerMismatch("No input schema to check the Mcp-Param headers against") : nil
        }
    }

    /// The `x-mcp-header` parameters of a listed tool.
    enum ToolHeaders: Sendable {
        case valid([Tool.HeaderParameter])
        /// Hidden from `tools/list` for an invalid annotation.
        case invalid
    }

    /// What `tools/call` needs to know about a listed tool.
    struct ToolInfo: Sendable {
        let headers: ToolHeaders
        /// The declared support, with an unknown value read as `forbidden`.
        let taskSupport: TaskSupport
    }

    /// What one `tools/call` read from the `tools/list` handler for the called tool,
    /// so that its `parameterHeaderError` and `taskRuntime` checks share one pass.
    struct ToolListing {
        let info: ToolInfo?
    }

    /// The parameters and task support of `toolName` from `toolRegistry` (O(1) when
    /// `tools/list` is not overridden) or from one pass through the custom `tools/list`
    /// handler's pages under the caller's context. `listing` holds the pass for the
    /// rest of the call.
    ///
    /// - Throws: `CancellationError` when the call is cancelled.
    private func toolInfo(
        named toolName: String,
        context: HandlerContext,
        request: Request<AnyMethod>,
        listing: inout ToolListing?
    ) async throws -> ToolInfo? {
        if let listing { return listing.info }
        if usesRegistryForListTools {
            let info = toolRegistry.toolInfo(named: toolName)
            listing = ToolListing(info: info)
            return info
        }
        guard let handler = methodHandlers[ExactString(ListTools.name)] else { return nil }
        let outcome: ToolInfo??
        if let typedHandler = typedListToolsHandler {
            outcome = try await Self.listToolInfoTyped(
                typedHandler, targetName: toolName, context: context)
        } else {
            outcome = try await Self.listToolInfo(
                handler, targetName: toolName, context: context, request: request)
        }
        let info = outcome ?? nil
        listing = ToolListing(info: info)
        if outcome == nil {
            logger?.warning(
                "Cannot read the tools/list input schemas; calls with Mcp-Param headers are refused")
        }
        return info
    }

    /// Returns `.some(info)` when pagination succeeded (`info` is `nil` if `targetName` was unlisted),
    /// or `nil` when `tools/list` failed or hit `maxToolListPages`.
    private static func listToolInfoTyped(
        _ handler: @Sendable (ListTools.Parameters, HandlerContext) async throws -> ListTools.Result,
        targetName: String,
        context: HandlerContext
    ) async throws -> ToolInfo?? {
        var matched: ToolInfo?
        var cursor: String?
        for _ in 0..<maxToolListPages {
            try Task.checkCancellation()
            let params = ListTools.Parameters(cursor: cursor)
            guard let result = try? await handler(params, context) else {
                try Task.checkCancellation()
                return nil
            }
            try Task.checkCancellation()
            for tool in result.tools where tool.name == targetName {
                let parameters = try? MCPRequestHeaders.parameters(in: tool.inputSchema)
                matched = ToolInfo(
                    headers: parameters.map(ToolHeaders.valid) ?? .invalid,
                    taskSupport: tool.execution?.taskSupport?.known ?? .forbidden)
            }
            guard let next = result.nextCursor else { return .some(matched) }
            cursor = next
        }
        return nil
    }

    private static func listToolInfo(
        _ handler: RequestHandlerBox<HandlerContext>,
        targetName: String,
        context: HandlerContext,
        request: Request<AnyMethod>
    ) async throws -> ToolInfo?? {
        var matched: ToolInfo?
        var cursor: String?
        for _ in 0..<maxToolListPages {
            try Task.checkCancellation()
            var params: [String: Value] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let list = Request<AnyMethod>(
                id: request.id, method: ListTools.name, params: .object(params), meta: request.meta)
            let response = try? await handler(list, context: context)
            try Task.checkCancellation()
            guard case .success(let result)? = response?.result else { return nil }
            for tool in result.objectValue?["tools"]?.arrayValue ?? [] {
                guard let name = tool.objectValue?["name"]?.stringValue, name == targetName else { continue }
                let parameters = try? MCPRequestHeaders.parameters(in: tool.objectValue?["inputSchema"] ?? .null)
                let support = tool.objectValue?["execution"]?.objectValue?["taskSupport"]?.stringValue
                matched = ToolInfo(
                    headers: parameters.map(ToolHeaders.valid) ?? .invalid,
                    taskSupport: support.map { TaskSupport(rawValue: $0).known } ?? .forbidden)
            }
            guard let next = result.objectValue?["nextCursor"]?.stringValue else { return .some(matched) }
            cursor = next
        }
        return nil
    }

    private static let maxToolListPages = 100

    private static let listResponsePrefix = Data(#"{"id":"#.utf8)
    private static let listResponseMiddle = Data(#","jsonrpc":"2.0","result":"#.utf8)
    private static let listResponseSuffix = Data("}".utf8)

    /// Assembles a sorted-key JSON-RPC 2.0 success response around pre-encoded `resultData`.
    private static func wrapSortedJSONRPCResult(id: ID, resultData: Data) -> Data {
        let idBytes = MCPJSON.encodeID(id)
        var data = Data()
        data.reserveCapacity(
            listResponsePrefix.count + idBytes.count + listResponseMiddle.count
                + resultData.count + listResponseSuffix.count)
        data.append(listResponsePrefix)
        data.append(idBytes)
        data.append(listResponseMiddle)
        data.append(resultData)
        data.append(listResponseSuffix)
        return data
    }

    /// Handles a typed `tools/list` request directly without `Value` materialization,
    /// using `ToolRegistry`'s pre-encoded result cache when serving registered tools without a cursor.
    private func handleListToolsDirectly(
        id: ID,
        rawData: Data?,
        request: AnyRequest,
        typedHandler: @Sendable (ListTools.Parameters, HandlerContext) async throws -> ListTools.Result,
        usesRegistry: Bool,
        context: HandlerContext,
        statelessAnnotation: StatelessResponseAnnotation?
    ) async throws -> EncodedHandlerResponse {
        let typedRequest = try RequestHandlerBox<HandlerContext>.decodeTypedRequest(
            ListTools.self, rawData: rawData, request: request, using: decoder)

        let policy = ListToolsPostProcessing(context: context)

        if usesRegistry && typedRequest.params.cursor == nil {
            let currentGeneration = toolRegistry.generation
            let cacheKey = ToolRegistry.ListCacheKey(
                isStateless: context.isStateless,
                stripExecution: policy.stripExecution)
            let resultData: Data
            if let cached = toolRegistry.cachedListResult(for: cacheKey) {
                resultData = cached
            } else {
                let needsNameWarning = warnedToolRegistryGeneration != currentGeneration
                let checkRegistryHeaders = policy.dropInvalidHeaderTools && toolRegistry.hasAnyHeaderAnnotations
                let tools = postProcessListedTools(
                    toolRegistry.orderedEntries,
                    policy: policy,
                    warnNames: needsNameWarning,
                    name: { $0.tool.name },
                    hasInvalidHeader: { entry in
                        guard checkRegistryHeaders, case .invalid = entry.toolInfo.headers else { return nil }
                        return Self.invalidHeaderError(in: entry.tool.inputSchema)
                    },
                    hasExecution: { $0.tool.execution != nil },
                    clearingExecution: { $0.tool.execution = nil }
                ).items.map(\.tool)
                if needsNameWarning {
                    warnedToolRegistryGeneration = currentGeneration
                }
                let result = ListTools.Result(tools: tools)
                // `resultData` is wrapped inside `{"id":...,"jsonrpc":"2.0","result":<resultData>}`,
                // so count the enclosing `result` container toward `Value.maximumCodingDepth`.
                resultData = try Value.withEncodingDepthOffset(1) {
                    if let statelessAnnotation {
                        try encoder.encode(
                            StatelessAnnotatedResultBox(
                                result: result,
                                serverInfoValue: statelessAnnotation.serverInfoValue,
                                serverInfoMeta: statelessAnnotation.serverInfoMeta,
                                cacheHint: statelessAnnotation.effectiveCacheHint))
                    } else {
                        try encoder.encode(result)
                    }
                }
                toolRegistry.storeCachedListResult(resultData, for: cacheKey)
            }
            return .encoded(Self.wrapSortedJSONRPCResult(id: id, resultData: resultData))
        }

        var result = try await typedHandler(typedRequest.params, context)
        let processed = postProcessListedTools(
            result.tools,
            policy: policy,
            name: \.name,
            hasInvalidHeader: { Self.invalidHeaderError(in: $0.inputSchema) },
            hasExecution: { $0.execution != nil },
            clearingExecution: { $0.execution = nil })
        if processed.modified {
            result.tools = processed.items
        }
        if let statelessAnnotation {
            let envelope = DirectAnnotatedResponse(
                id: id,
                result: result,
                serverInfoValue: statelessAnnotation.serverInfoValue,
                serverInfoMeta: statelessAnnotation.serverInfoMeta,
                cacheHint: statelessAnnotation.effectiveCacheHint)
            return .encoded(try encoder.encode(envelope))
        }
        return .encoded(try encoder.encode(Response<ListTools>(id: id, result: .success(result))))
    }

    /// Protocol-dependent post-processing policy applied to `tools/list` results.
    private struct ListToolsPostProcessing {
        let dropInvalidHeaderTools: Bool
        let stripExecution: Bool

        init(context: HandlerContext) {
            self.dropInvalidHeaderTools = context.isStateless
            self.stripExecution = context.profile?.taskGeneration != .v1
        }
    }

    private static func invalidHeaderError(in schema: Value) -> (any Swift.Error)? {
        do {
            _ = try MCPRequestHeaders.parameters(in: schema)
            return nil
        } catch {
            return error
        }
    }

    private func logInvalidHeaderTool(named name: String, error: any Swift.Error) {
        logger?.warning(
            "Tool not listed: invalid x-mcp-header annotation",
            metadata: [
                "tool": "\(LogRedaction.peerText(name))",
                "error": "\(LogRedaction.error(error))",
            ])
    }

    /// Applies every `tools/list` post-processing rule (SEP-986 name warnings, SEP-2243
    /// invalid `x-mcp-header` filtering on stateless requests, and `execution` stripping
    /// outside 2025-11-25) through one shared helper across typed, cached-registry, and
    /// `Value`-based paths.
    private func postProcessListedTools<Element>(
        _ items: [Element],
        policy: ListToolsPostProcessing,
        warnNames: Bool = true,
        name: (Element) -> String?,
        hasInvalidHeader: (Element) -> (any Swift.Error)?,
        hasExecution: (Element) -> Bool,
        clearingExecution: (inout Element) -> Void
    ) -> (items: [Element], modified: Bool) {
        if warnNames {
            warnAboutToolNames(in: items.compactMap(name))
        }
        var result = items
        var modified = false
        if policy.dropInvalidHeaderTools {
            var valid: [Element]?
            for (index, item) in result.enumerated() {
                if let error = hasInvalidHeader(item) {
                    if valid == nil {
                        valid = Array(result[..<index])
                    }
                    logInvalidHeaderTool(named: name(item) ?? "?", error: error)
                } else {
                    valid?.append(item)
                }
            }
            if let valid {
                result = valid
                modified = true
            }
        }
        if policy.stripExecution, result.contains(where: hasExecution) {
            for index in result.indices {
                clearingExecution(&result[index])
            }
            modified = true
        }
        return (result, modified)
    }

    /// Applies `postProcessListedTools` to a `Value`-backed `tools/list` response.
    private func postProcessListToolsResponse(
        _ response: Response<AnyMethod>,
        policy: ListToolsPostProcessing
    ) -> Response<AnyMethod> {
        guard case .success(let value) = response.result,
            var object = value.objectValue,
            let tools = object[ListTools.Result.CodingKeys.tools.rawValue]?.arrayValue
        else { return response }
        let processed = postProcessListedTools(
            tools,
            policy: policy,
            name: { $0.objectValue?[Tool.CodingKeys.name.rawValue]?.stringValue },
            hasInvalidHeader: { tool in
                Self.invalidHeaderError(
                    in: tool.objectValue?[Tool.CodingKeys.inputSchema.rawValue] ?? .null)
            },
            hasExecution: { $0.objectValue?[Tool.CodingKeys.execution.rawValue] != nil },
            clearingExecution: { tool in
                guard var fields = tool.objectValue else { return }
                fields[Tool.CodingKeys.execution.rawValue] = nil
                tool = .object(fields)
            })
        guard processed.modified else { return response }
        object[ListTools.Result.CodingKeys.tools.rawValue] = .array(processed.items)
        return Response(id: response.id, result: Swift.Result.success(.object(object)))
    }

    /// Logs the names in a `tools/list` result that do not have the format
    /// the specification recommends, or that appear more than once in it
    /// (SEP-986), each once. The result is sent unchanged.
    private func warnAboutToolNames(in names: [String]) {
        for (name, problem) in toolNameWarnings.warnings(for: names, checkDuplicates: true) {
            logger?.warning(
                "Tool name does not follow the specification (SEP-986): \(problem)",
                metadata: ["tool": "\(LogRedaction.peerText(name))"])
        }
    }

    /// Dispatches an incoming notification from the receive loop: runs built-in
    /// cancellation handling immediately without blocking, and queues user-registered
    /// handlers for FIFO execution off the receive loop.
    private func dispatchIncomingNotification(_ message: Message<AnyNotification>, generation: Int) {
        guard generation == connectionGeneration else { return }
        logger?.trace(
            "Processing notification",
            metadata: ["method": "\(LogRedaction.peerText(message.method))"])

        // A strict server ignores notifications of handshake clients before
        // `initialize`; a notification is never answered, not even with an
        // error. A connection that served a stateless request has a
        // 2026-07-28 client, which never initializes, and a cancellation is
        // always let through.
        if configuration.isStrict, !isInitialized, !isSessionless, !servedStatelessRequest,
            !message.method.isExactly(InitializedNotification.name),
            !message.method.isExactly(CancelledNotification.name)
        {
            logger?.warning(
                "Notification before initialize ignored",
                metadata: ["method": "\(LogRedaction.peerText(message.method))"])
            return
        }

        if message.method.isExactly(CancelledNotification.name) {
            handleBuiltInCancellation(message)
        }

        guard notificationHandlers[ExactString(message.method)]?.isEmpty == false else { return }
        if case .dropped? = notificationQueue?.yield(message) {
            logger?.warning(
                "Dropped incoming notification because notification queue is full",
                metadata: ["method": "\(LogRedaction.peerText(message.method))"])
        }
    }

    private func handleQueuedNotification(_ message: Message<AnyNotification>, generation: Int) async -> Bool {
        guard !Task.isCancelled, generation == connectionGeneration, !isStopping, !isEndingLoop, loopOutcome == nil else {
            return false
        }
        await handleMessage(message, generation: generation)
        return true
    }

    private func handleMessage(_ message: Message<AnyNotification>, generation: Int) async {
        // Find notification handlers for this method
        guard let handlers = notificationHandlers[ExactString(message.method)] else { return }

        // Convert notification parameters to concrete type and call handlers
        for entry in handlers {
            guard !Task.isCancelled, generation == connectionGeneration, !isStopping, !isEndingLoop, loopOutcome == nil else {
                break
            }
            do {
                try await entry.box(message)
            } catch {
                logger?.error(
                    "Error handling notification",
                    metadata: [
                        "method": "\(LogRedaction.peerText(message.method))",
                        "error": "\(LogRedaction.error(error))",
                    ])
            }
        }
    }

    private func handleResponse(_ response: Response<AnyMethod>) async {
        guard let id = response.id else {
            var metadata: Logger.Metadata = [:]
            switch response.result {
            case .success:
                metadata["kind"] = "success"
            case .failure(let error):
                metadata["kind"] = "error"
                metadata["code"] = "\(error.code)"
            }
            logger?.warning(
                "Received response with null ID",
                metadata: metadata
            )
            return
        }
        if let pendingRequest = self.removePendingResponse(id: id)?.pending {
            switch response.result {
            case .success(let value):
                pendingRequest.resume(returning: value)
            case .failure(let error):
                pendingRequest.resume(throwing: error)
            }
        } else {
            logger?.warning(
                "Received response for unknown request",
                metadata: ["id": "\(LogRedaction.peerID(id))"]
            )
        }
    }

    /// Sends an out-of-band error reply (`-32700`, `-32600`, duplicate-ID refusal, empty-batch
    /// error, or invalid-only batch array) off the receive loop through a bounded per-connection
    /// FIFO queue drained by a single serial task, so pipelined bursts on healthy transports are
    /// never dropped while stalled peers cannot block subsequent requests or exhaust memory.
    @discardableResult
    private func enqueueErrorReply<T: ErrorReplyPayload>(
        _ payload: T,
        generation: Int,
        requestID: ID? = nil,
        admissionOwners: [ID: UInt64] = [:]
    ) -> Bool {
        guard generation == connectionGeneration,
            !isStopping,
            !isEndingLoop,
            loopOutcome == nil,
            !errorReplyQueue.isClosed,
            connection != nil
        else {
            return false
        }
        if payload.minimumEncodedBytes(exceeding: errorReplyQueueByteCapacity) {
            logOversizedErrorReplyDropped()
            return false
        }
        let remainingBytes = max(0, errorReplyQueueByteCapacity - errorReplyQueue.totalBytes)
        guard
            errorReplyQueue.hasItemCapacity(itemCapacity: Self.errorReplyQueueCapacity),
            !payload.minimumEncodedBytes(exceeding: remainingBytes)
        else {
            logErrorReplyDropped()
            return false
        }

        let data: Data
        do {
            errorReplyEncodeCount += 1
            data = try encoder.encode(payload)
        } catch {
            logErrorReplySendFailure(error, requestID: requestID)
            return false
        }

        if data.count > errorReplyQueueByteCapacity {
            logOversizedErrorReplyDropped(payloadBytes: data.count)
            return false
        }

        guard
            errorReplyQueue.enqueue(
                .init(data: data, requestID: requestID, admissionOwners: admissionOwners),
                capacity: Self.errorReplyQueueCapacity,
                byteCapacity: errorReplyQueueByteCapacity)
        else {
            logErrorReplyDropped(payloadBytes: data.count)
            return false
        }

        if errorReplyQueue.drainTask == nil {
            errorReplyQueue.drainID &+= 1
            let drainID = errorReplyQueue.drainID
            errorReplyQueue.drainTask = Task { [weak self] in
                await self?.drainErrorReplies(generation: generation, drainID: drainID)
            }
        }
        return true
    }

    private func logErrorReplyDropped(payloadBytes: Int? = nil) {
        guard !errorReplyQueue.didLogDrop else { return }
        errorReplyQueue.didLogDrop = true
        var metadata: Logger.Metadata = [
            "limit": "\(Self.errorReplyQueueCapacity)",
            "byteLimit": "\(errorReplyQueueByteCapacity)",
            "queuedBytes": "\(errorReplyQueue.totalBytes)",
        ]
        if let payloadBytes {
            metadata["payloadBytes"] = "\(payloadBytes)"
        }
        logger?.warning(
            "Dropping error reply because error reply queue is full",
            metadata: metadata)
    }

    private func logOversizedErrorReplyDropped(payloadBytes: Int? = nil) {
        guard !errorReplyQueue.didLogOversizedDrop else { return }
        errorReplyQueue.didLogOversizedDrop = true
        var metadata: Logger.Metadata = [
            "byteLimit": "\(errorReplyQueueByteCapacity)",
            "queuedBytes": "\(errorReplyQueue.totalBytes)",
        ]
        if let payloadBytes {
            metadata["payloadBytes"] = "\(payloadBytes)"
        }
        logger?.warning(
            "Dropping oversized error reply because it exceeds error reply byte capacity",
            metadata: metadata)
    }

    private func drainErrorReplies(generation: Int, drainID: UInt64) async {
        defer {
            if errorReplyQueue.drainID == drainID {
                errorReplyQueue.completeSend()
                errorReplyQueue.drainTask = nil
                if errorReplyQueue.pendingCount <= Self.errorReplyQueueCapacity / 2,
                    errorReplyQueue.totalBytes <= errorReplyQueueByteCapacity / 2
                {
                    errorReplyQueue.didLogDrop = false
                }
            }
        }
        while !Task.isCancelled,
            generation == connectionGeneration,
            loopOutcome == nil,
            !isStopping,
            errorReplyQueue.drainID == drainID,
            let connection,
            let next = errorReplyQueue.dequeue()
        {
            releaseRefusedAdmissionOwners(next.admissionOwners, generation: generation)
            do {
                try await connection.send(next.data)
            } catch {
                guard generation == connectionGeneration, errorReplyQueue.drainID == drainID else { return }
                if !Task.isCancelled {
                    logErrorReplySendFailure(error, requestID: next.requestID)
                }
                if case .connectionClosed = error as? MCPError {
                    errorReplyQueue.reset()
                    refusedRequestOwners.removeAll()
                    return
                }
                if case .notConnected = error as? MCPError {
                    errorReplyQueue.reset()
                    refusedRequestOwners.removeAll()
                    return
                }
            }
            guard errorReplyQueue.drainID == drainID else { return }
            errorReplyQueue.completeSend()
            if errorReplyQueue.pendingCount <= Self.errorReplyQueueCapacity / 2,
                errorReplyQueue.totalBytes <= errorReplyQueueByteCapacity / 2
            {
                errorReplyQueue.didLogDrop = false
            }
        }
    }

    private func logErrorReplySendFailure(_ error: any Swift.Error, requestID: ID?) {
        var metadata: Logger.Metadata = ["error": "\(LogRedaction.error(error))"]
        if let requestID {
            metadata["id"] = "\(LogRedaction.peerID(requestID))"
        }
        logger?.error("Failed to send error response", metadata: metadata)
    }

    /// The handshake revisions this server serves, newest first.
    private var handshakeVersions: [String] {
        configuration.protocolVersions.filter { Version.handshake.contains($0) }
    }

    /// Whether this connection has served a stateless (2026-07-28) request.
    private var servedStatelessRequest = false

    private func markServedStatelessRequest(generation: Int) {
        guard generation == connectionGeneration else { return }
        servedStatelessRequest = true
    }

    /// Whether the transport has no connection or session, so that each
    /// handshake request stands alone (``StatelessHTTPServerTransport``).
    private var isSessionless: Bool {
        connection?.isSessionless ?? false
    }

    /// Validate the client capabilities.
    /// Throws an error if the server is configured to be strict and the capability is not supported.
    private func validateClientCapability<T>(
        _ keyPath: KeyPath<Client.Capabilities, T?>,
        _ name: String,
        context: HandlerContext? = nil
    )
        throws
    {
        try validateClientCapability(name, context: context) { $0[keyPath: keyPath] != nil }
    }

    /// Throws -32601 when the client did not declare a capability. Checks only
    /// in strict mode, unless `evenIfNotStrict` is set.
    private func validateClientCapability(
        _ name: String, evenIfNotStrict: Bool = false, context: HandlerContext? = nil,
        _ isDeclared: (Client.Capabilities) -> Bool
    ) throws {
        guard configuration.isStrict || evenIfNotStrict else { return }
        guard let capabilities = context?.clientCapabilities ?? clientCapabilities else {
            // A sessionless handshake request carries no capabilities:
            // let the client answer.
            if isSessionless { return }
            throw MCPError.methodNotFound("Client capabilities not initialized")
        }
        guard isDeclared(capabilities) else {
            throw MCPError.methodNotFound("\(name) is not supported by the client")
        }
    }

    private func registerDefaultHandlers() {
        // The handlers are stored on the server: capturing it strongly would
        // keep every started server alive.

        // Initialize
        registerDefault(Initialize.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.handleDefaultInitialize(params, context: context)
        }

        // Ping
        registerDefault(Ping.self) { _, _ in return Ping.Result() }

        // Log level (handshake connections; 2026-07-28 sets it per request)
        if capabilities.logging != nil {
            registerDefault(SetLoggingLevel.self) { [weak self] params, context in
                guard let self else { throw MCPError.internalError("Server is gone") }
                try await self.setClientLogLevel(params.level, context: context)
                return SetLoggingLevel.Result()
            }
        }

        // Notification streams (2026-07-28 and later)
        registerDefault(OpenSubscriptionStream.self) { [weak self] params, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return try await self.serveListen(params, context: context)
        }

        // Discovery (2026-07-28 and later)
        registerDefault(DiscoverServer.self) { [weak self] _, context in
            guard let self else { throw MCPError.internalError("Server is gone") }
            return DiscoverServer.Result(
                supportedVersions: self.configuration.protocolVersions,
                capabilities: await self.advertisedCapabilities(
                    for: context.protocolVersion ?? Version.stateless[0]),
                instructions: self.instructions
            )
        }
    }

    private func handleDefaultInitialize(
        _ params: Initialize.Parameters,
        context: HandlerContext
    ) throws -> Initialize.Result {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard !isStopping, connection != nil else {
            throw MCPError.connectionClosed
        }
        // Behind a sessionless transport every client sends its own
        // `initialize`; the server keeps no per-client state.
        guard isSessionless || !isInitialized else {
            throw MCPError.invalidRequest("Server is already initialized")
        }

        // Negotiate among the configured handshake revisions.
        guard let newest = handshakeVersions.first else {
            throw MCPError.unsupportedProtocolVersion(
                supported: configuration.protocolVersions,
                requested: params.protocolVersion)
        }

        // The request context has no client capabilities yet; behind a
        // sessionless transport it never has them (SEP-2577).
        DeprecationNotices.current.log(forClient: params.capabilities, to: logger)

        let clientRequestedVersion = params.protocolVersion
        let negotiatedProtocolVersion =
            handshakeVersions.contains(clientRequestedVersion) ? clientRequestedVersion : newest

        let advertised = advertisedCapabilities(for: negotiatedProtocolVersion)

        if !isSessionless {
            clientInfo = params.clientInfo
            clientCapabilities = params.capabilities
            protocolVersion = negotiatedProtocolVersion
            negotiatedCapabilities = advertised
            isInitialized = true
        }

        return Initialize.Result(
            protocolVersion: negotiatedProtocolVersion,
            capabilities: advertised,
            serverInfo: info,
            instructions: instructions
        )
    }

    /// Records session state when a custom `Initialize` handler succeeds on a stateful connection.
    private func completeCustomInitialize(
        params: Initialize.Parameters,
        protocolVersion: String,
        capabilities: Capabilities?,
        generation: Int,
        context: HandlerContext
    ) {
        guard generation == connectionGeneration, !isStopping, connection != nil, !isSessionless, !isInitialized else {
            return
        }
        guard !Task.isCancelled, (try? context.lifetime.check()) != nil else { return }
        clientInfo = params.clientInfo
        clientCapabilities = params.capabilities
        self.protocolVersion = protocolVersion
        negotiatedCapabilities = capabilities ?? Capabilities()
        isInitialized = true
    }

    /// Records the level of `logging/setLevel`. Behind a sessionless
    /// transport there is no connection to record it for.
    private func setClientLogLevel(_ level: LogLevel, context: HandlerContext) throws {
        try Task.checkCancellation()
        try context.lifetime.check()
        guard !isStopping, connection != nil else {
            throw MCPError.connectionClosed
        }
        guard !isSessionless else { return }
        clientLogLevel = level
    }

    /// Records a request received on the connection in `startingRequests`,
    /// before its task starts, so that a cancellation arriving first is kept.
    /// Returns `false`, recording nothing, for a request whose id is in
    /// flight, not answered yet: it is answered with -32600, and the entries
    /// of the request that has the id, which its cancellation and cleanup
    /// use, are kept.
    ///
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic#requests
    private func admit(_ id: ID) -> Bool {
        // The request ID MUST NOT match the ID of any other request the
        // sender has issued and not yet received a response for (2026-07-28
        // basic, Requests). 2025-11-25 forbids any reuse within the session;
        // only the reuse of an id in flight is refused, under either revision.
        guard startingRequests[id] == nil, pendingRequestTasks[id] == nil, listenRequests[id] == nil,
            admissionOwners[id] == nil, refusedRequestOwners[id] == nil
        else {
            return false
        }
        startingRequests[id] = false
        return true
    }

    /// `batch` with its requests admitted in order (``admit(_:)``): a request
    /// whose id is in flight, or taken by an earlier request of the batch,
    /// becomes an invalid item, answered with -32600 in the batch's reply.
    private func admittingRequests(of batch: Batch) -> Batch {
        Batch(
            items: batch.items.map { item in
                guard case .request(let request) = item, !admit(request.id) else { return item }
                return .invalid(id: request.id, reason: Self.inProgress(request.id))
            })
    }

    /// The reason of the -32600 for a request whose id is in flight.
    private static func inProgress(_ id: ID) -> String {
        "A request with id \(id) is already in progress"
    }

    /// Cancels the handler of the request `id` and stops tracking it. A
    /// request whose handler task is not registered yet is cancelled when it
    /// registers. Returns `false` for a request that is unknown or complete.
    private func cancelRequestHandler(id: ID) -> Bool {
        if let queued = admissionFIFO.remove(id: id) {
            startingRequests.removeValue(forKey: id)
            releaseAdmissionOwner(id, token: queued.token)
            if let batchToken = queued.batchToken, let index = queued.batchIndex,
                let batch = completeAdmissionBatchItem(batchToken, index: index, reply: nil)
            {
                // Reuse the queue position just freed by cancellation for final delivery.
                // No handler task is allocated while that delivery waits for a slot.
                if batch.replies.allSatisfy({ $0 == nil }) {
                    releaseAdmissionOwners(batch.owners)
                } else {
                    admissionBatches[batchToken] = batch
                    nextAdmissionToken &+= 1
                    let delivery = AdmissionWork(
                        token: nextAdmissionToken, generation: queued.generation, request: nil,
                        rawData: nil, paramsMaterialized: true, batchToken: batchToken, batchIndex: nil)
                    admissionFIFO.append(delivery)
                }
            }
            drainAdmissionFIFO()
            return true
        }
        if let task = pendingRequestTasks.removeValue(forKey: id) {
            // Cancellation releases correlation, but not the execution/delivery slot.
            admissionOwners.removeValue(forKey: id)
            if let lifetime = pendingRequestLifetimes.removeValue(forKey: id) {
                lifetime.cancel()
                clearContextSends(for: lifetime, generation: connectionGeneration)
            }
            task.cancel()
            return true
        }
        guard startingRequests[id] != nil else { return false }
        startingRequests[id] = true
        return true
    }

    private func handleBuiltInCancellation(_ message: Message<AnyNotification>) {
        do {
            let data = try encoder.encode(message)
            let typed = try decoder.decode(Message<CancelledNotification>.self, from: data)
            let requestID = typed.params.requestID
            let reason = typed.params.reason

            logger?.debug(
                "Received cancellation notification",
                metadata: [
                    "requestId": requestID.map { "\(LogRedaction.peerID($0))" } ?? "none",
                    "reason": reason.map { "\(LogRedaction.peerText($0))" } ?? "none",
                ]
            )

            guard let requestID = requestID else {
                logger?.warning(
                    "Received cancellation notification with no requestId (violates spec MUST)",
                    metadata: ["reason": reason.map { "\(LogRedaction.peerText($0))" } ?? "none"]
                )
                return
            }

            // Cancel the pending request task if it exists and remove from tracking
            if cancelRequestHandler(id: requestID) {
                logger?.debug(
                    "Cancelled request",
                    metadata: ["requestId": "\(LogRedaction.peerID(requestID))"]
                )
            } else {
                // Request may have already completed or is unknown
                // Per MCP spec, we should ignore this gracefully
                logger?.trace(
                    "Cancellation notification for unknown or completed request",
                    metadata: ["requestId": "\(LogRedaction.peerID(requestID))"]
                )
            }
        } catch {
            logger?.error(
                "Error handling notification",
                metadata: [
                    "method": "\(LogRedaction.peerText(message.method))",
                    "error": "\(LogRedaction.error(error))",
                ])
        }
    }

    /// Removed in 1.0: cancel the task awaiting `requestSampling`, `requestElicitation`,
    /// or `listRoots` instead so the server withdraws the request and sends
    /// `notifications/cancelled`.
    @available(*, unavailable, message: "Cancel the task awaiting requestSampling, requestElicitation, or listRoots instead")
    public func cancelRequest(_ requestID: ID, reason: String? = nil) async throws {
        fatalError()
    }
}

extension Server.Batch: Decodable {
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var items: [Item] = []
        while !container.isAtEnd {
            items.append(try container.decode(Item.self))
        }
        self.items = items
    }
}

extension Server.Batch.Item: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id
    }

    /// Classifies an item as ``JSONRPCMessageKind`` does for a single
    /// message. An item that is not a request, a notification or a response
    /// is invalid: its -32600 carries its `id` when it is a string or an
    /// integer. An unreadable response is an ``invalidResponse(answering:reason:)``,
    /// because its `id` names a request of this server, not one of the peer.
    init(from decoder: Decoder) throws {
        let format = "Invalid batch item format"
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = .invalid(id: nil, reason: format)
            return
        }
        let isNull = (try? container.decodeNil(forKey: .id)) == true
        let id = isNull ? nil : try? container.decode(ID.self, forKey: .id)

        switch try? JSONRPCMessageKind(from: decoder) {
        case .invalid(_, let id, let reason):
            self = .invalid(id: id, reason: reason)
        case .request:
            if let request = try? Request<AnyMethod>(from: decoder) {
                self = .request(request)
            } else {
                self = .invalid(id: id, reason: format)
            }
        case .notification:
            if let notification = try? Message<AnyNotification>(from: decoder) {
                self = .notification(notification)
            } else {
                self = .invalid(id: nil, reason: format)
            }
        case .response:
            if let response = try? Response<AnyMethod>(from: decoder) {
                self = .response(response)
            } else {
                self = .invalidResponse(answering: id, reason: format)
            }
        case .invalidResponse:
            self = .invalidResponse(answering: id, reason: InvalidRequestReason.jsonrpc)
        case nil:
            // Neither a request, a notification nor a response, such as
            // `{"jsonrpc": "2.0", "id": 7}`. One with a `result` or an `error`
            // is classified as a response whenever its `id` can be read, so
            // its `id` here is `nil`.
            self = .invalid(id: id, reason: format)
        }
    }
}

/// Payload accepted by `Server.enqueueErrorReply`, able to reject guaranteed-oversized
/// replies before allocating a JSON buffer.
protocol ErrorReplyPayload: Encodable, Sendable {
    /// Returns `true` when this payload's minimum possible encoded UTF-8 byte length strictly
    /// exceeds `limit`. Must never overestimate the actual encoded byte length.
    func minimumEncodedBytes(exceeding limit: Int) -> Bool
}

extension Array: ErrorReplyPayload where Element == Server.BatchReply {
    func minimumEncodedBytes(exceeding limit: Int) -> Bool {
        if isEmpty {
            return 2 > limit
        }
        let minElementStride = Server.BatchReply.minimumPossibleEncodedBytes + 1
        guard limit >= 1, count <= (limit - 1) / minElementStride else {
            return true
        }
        var total = 1 + count // `[` + `]` + (count - 1) commas
        for reply in self {
            let replyMin = reply.minimumEncodedByteCount
            if replyMin > limit - total {
                return true
            }
            total += replyMin
        }
        return false
    }
}
